// The one truth of "which file the text names" (REQ-F-04 T0-B), shared by the engine (what may be offered) and the
// service (whether a card on screen still fits the text). Parsing gives two things:
//
// - a mention: the text names some file (a supported extension in it, or a quoted name). Then only a named file may
//   be offered, never the newest one;
// - targets: the names whose bounds are proven. Only these can match a file; a mention without one offers nothing.
//
// A bound is proven by a quote, or for an unquoted name by a space (or the start, or a colon) on its left and a
// space, the end or sentence punctuation on its right, a first letter or digit, and a word before it that cannot be
// the first part of a longer name (a verb, preposition or determiner). `Final Q4 Budget.pdf`, `项目blue.pdf` and
// `请把blue.pdf发给我` therefore name no file a card may offer; `attach blue.pdf`, `请把 blue.pdf 发给我` and
// `“Final Q4 Budget.pdf”` do.
import { extname } from "node:path";

/** Links are never a file name. */
const LINK = /^(?:https?:\/\/|www\.)/iu;
/**
 * A bare web domain is never a file name; only web-only top-level domains count, so a domain that is also a file
 * extension (`.ai`, `.md`) stays a file name (`logo.ai`).
 */
const WEB_DOMAIN = /^[\w-]+(?:\.[\w-]+)*\.(?:com|org|net|gov|edu|cn|jp|de|fr|uk)$/iu;
export const FILE_EXTENSIONS_PATTERN =
  "pdf|png|jpe?g|webp|heic|gif|svg|m4a|mp3|wav|mp4|mov|docx?|xlsx?|pptx?|csv|md|markdown|txt|rtf|zip|tar|gz|tgz|7z|rar|fig|sketch|key|pages|numbers|psd|ai|json|yaml|yml|log|epub";
/** A supported extension right after a name character, anywhere: `blue.pdf`, `项目blue.pdf发`, `budget.pdf.zip`. */
const MENTION = new RegExp(
  String.raw`[^\s]\.(?:${FILE_EXTENSIONS_PATTERN})(?![A-Za-z0-9_])`,
  "iu"
);
/** A whole unquoted name: it ends in a supported extension. */
const ENDS_WITH_EXTENSION = new RegExp(
  String.raw`\.(?:${FILE_EXTENSIONS_PATTERN})$`,
  "iu"
);
/** CJK characters: an unquoted name never holds them (its bounds cannot be told from the words around it). */
const CJK = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u;
/** Sentence punctuation after a name, which is not part of it. */
const TRAILING_PUNCTUATION = /[.,;:!?)\]，。！？；：、）]+$/u;
/** A quoted name: “…”, "…", 「…」, `…`. */
const QUOTED_NAME =
  /“([^”]{2,120})”|"([^"]{2,120})"|「([^」]{2,120})」|`([^`]{2,120})`/gu;
/** Action verbs that introduce a file argument directly (never prepositions or title words like `review`). */
const DIRECT_VERBS = new Set(
  (
    "attach attaching attached send sending sent share sharing shared upload uploading uploaded forward forwarding " +
    "see check open find here's"
  ).split(" ")
);
/** Optional noun label directly before an unquoted file name (`attach the file logo.ai`). */
const NOUN_LABELS = new Set(
  "file document doc pdf image screenshot photo video audio recording".split(" ")
);
/** Optional determiner directly before an unquoted file name or noun label. */
const DETERMINERS = new Set("the this that my our your a an".split(" "));
/** Indirect object pronouns that may sit between a verb and its file argument (`send me blue.pdf`). */
const RECIPIENTS = new Set("me you him her them us".split(" "));
/** Prefixes before a colon that name a file label (`file:blue.pdf`, `文件：blue.pdf`). */
const COLON_LABEL = /^(?:|file|doc|document|attachment|文件|附件|图片|截图|资料)$/iu;
/** Chinese verb endings that directly introduce a file (`请把 blue.pdf`, `发你 blue.pdf`, `发给你 blue.pdf`). */
const LEAD_ENDING =
  /(?:[把发给传看附是]|(?:发|给|传|发给)(?:你|您|我|他|她|大家|一下|个))$/u;

export function normalizeFileName(value: string) {
  return value.normalize("NFKC").trim().toLowerCase();
}

export interface FileTarget {
  /** The normalized name as written. */
  name: string;
  /** A quoted name (which may omit its extension), or an unquoted name with proven bounds. */
  kind: "quoted" | "file_name";
}

export interface FileMention {
  /** The text names some file: no recent file may be offered in its place. */
  hasExplicitMention: boolean;
  /** The names with proven bounds; empty when none (then no file is offered). */
  targets: FileTarget[];
}

function cleanWord(word: string) {
  return word.toLowerCase().replace(/[.,;!?]+$/u, "");
}

/**
 * Finds the start of the unambiguous file argument right before `index`, scanning forward from the FIRST command
 * verb in `words[0..index-1]` (or from 0 when no command verb appears). Every single token between that command
 * start and `index` must be consumed by `[recipient]? [determiner]? [nounLabel]?` — leaving zero unconsumed title
 * words like `Quarterly Review` in `Please attach Quarterly Review Notes.pdf`, `Open Source` in
 * `Please attach Open Source Guide.pdf`, or `Statement of` in `Please attach Statement of Work.pdf`.
 */
function leadChainAllowed(
  words: readonly string[],
  index: number,
  colonPrefix: string | null
) {
  if (colonPrefix !== null) return COLON_LABEL.test(colonPrefix);
  if (index === 0) return true;
  let argStart = 0;
  let afterVerb = false;
  for (let i = 0; i < index; i += 1) {
    const raw = words[i]!;
    const cleaned = cleanWord(raw);
    if (LEAD_ENDING.test(raw) || DIRECT_VERBS.has(cleaned)) {
      argStart = i + 1;
      afterVerb = true;
      break;
    }
    if (cleaned === "is" && i > 0) {
      const subject = cleanWord(words[i - 1]!);
      if (
        subject === "here" ||
        subject === "this" ||
        subject === "that" ||
        subject === "it"
      ) {
        argStart = i + 1;
        afterVerb = true;
        break;
      }
    }
  }
  let cursor = argStart;
  if (afterVerb && cursor < index && RECIPIENTS.has(cleanWord(words[cursor]!)))
    cursor += 1;
  if (cursor < index && DETERMINERS.has(cleanWord(words[cursor]!))) cursor += 1;
  if (cursor < index && NOUN_LABELS.has(cleanWord(words[cursor]!))) cursor += 1;
  return cursor === index;
}

/** Parses what the text says about files: see the top of this file. */
export function parseFileMention(text: string): FileMention {
  const targets: FileTarget[] = [];
  for (const match of text.matchAll(QUOTED_NAME)) {
    const name = normalizeFileName(match[1] ?? match[2] ?? match[3] ?? match[4] ?? "");
    if (name) targets.push({ kind: "quoted", name });
  }
  const words = text
    .replace(QUOTED_NAME, " ")
    .split(/\s+/u)
    .filter(
      (word) =>
        word &&
        !LINK.test(word) &&
        !WEB_DOMAIN.test(word.replace(TRAILING_PUNCTUATION, ""))
    );
  let mentioned = targets.length > 0;
  words.forEach((word, index) => {
    if (!MENTION.test(word)) return;
    mentioned = true;
    // A colon inside the word ends a file label (`文件：blue.pdf`); the name is what follows it.
    const colon = Math.max(word.lastIndexOf(":"), word.lastIndexOf("："));
    const name = word.slice(colon + 1).replace(TRAILING_PUNCTUATION, "");
    const colonPrefix = colon >= 0 ? word.slice(0, colon) : null;
    if (
      ENDS_WITH_EXTENSION.test(name) &&
      /^[\p{L}\p{N}]/u.test(name) &&
      !CJK.test(name) &&
      leadChainAllowed(words, index, colonPrefix)
    )
      targets.push({ kind: "file_name", name: normalizeFileName(name) });
  });
  return { hasExplicitMention: mentioned, targets };
}

/** The proven targets alone (see `parseFileMention`). */
export function extractExplicitFileTargets(text: string): FileTarget[] {
  return parseFileMention(text).targets;
}

/**
 * The file is one the text names, exactly: a quoted target with a supported extension equals its whole name (so
 * `“logo.ai”` never matches `logo.ai.zip`), a quoted target without an extension may equal its stem, and an unquoted
 * target equals its whole name.
 */
export function fileMatchesTargets(
  fileName: string,
  _text: string,
  targets: readonly FileTarget[]
) {
  const name = normalizeFileName(fileName);
  const stem = name.slice(0, name.length - extname(name).length);
  return targets.some((target) =>
    target.kind === "quoted"
      ? target.name === name ||
        (!ENDS_WITH_EXTENSION.test(target.name) && target.name === stem)
      : target.name === name
  );
}

/** The name Spotlight is asked for: the first target. */
export function spotlightQueryOf(targets: readonly FileTarget[]): string | null {
  return targets[0]?.name ?? null;
}
