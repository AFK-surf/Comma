// Explicit file-name parsing for Lane F's 0 ms exact-filename fast path (T0-A) and Spotlight lookup.
// Single invariant: every match is an exact [start, end) span on the single unrewritten NFC text,
// containing no excluded characters, with valid original-text boundaries for its match kind.

const WEB_TLD =
  "com|org|net|gov|edu|cn|jp|de|fr|uk|io|co|app|dev|me|tv|gg|xyz|info|biz|zone|surf|so";
const WEB_DOMAIN = new RegExp(String.raw`^[\w-]+(?:\.[\w-]+)*\.(?:${WEB_TLD})$`, "iu");
const URL_CHARS = String.raw`[^\s"“”「」` + "`" + String.raw`<>，。！？；：、（）]`;
const URL_BODY = String.raw`(?:(?:https?:\/\/|www\.)${URL_CHARS}+|(?<![\p{L}\p{N}_.-])[\w-]+(?:\.[\w-]+)*\.(?:${WEB_TLD})(?::\d{1,5})?[/?#]${URL_CHARS}*)`;
const URL_ENTITY = new RegExp(URL_BODY, "giu");
const LINK_WHOLE = new RegExp(String.raw`^${URL_BODY}$`, "iu");
const EMAIL_WHOLE =
  /^[^\s"“”「」`<>，。！？；：、（）,;:!?()[\]@]+@([^\s"“”「」`<>，。！？；：、（）,;:!?()[\]@]+)$/u;
const EMAIL_ENTITY =
  /[^\s"“”「」`<>，。！？；：、（）,;:!?()[\]@]+@([^\s"“”「」`<>，。！？；：、（）,;:!?()[\]@]+)/gu;

export const FILE_EXTENSIONS_PATTERN =
  "pdf|png|jpe?g|webp|heic|gif|tiff?|bmp|svg|m4a|mp3|wav|mp4|mov|m4v|avi|mkv|webm|docx?|xlsx?|pptx?|csv|tsv|md|markdown|txt|rtf|odt|ods|odp|zip|tar|gz|tgz|7z|rar|fig|sketch|key|pages|numbers|psd|ai|json|yaml|yml|log|epub";

export const KNOWN_EXTENSIONS_PATTERN = FILE_EXTENSIONS_PATTERN;
const UNQUOTED_EXTENSION_PATTERN = `${FILE_EXTENSIONS_PATTERN}|c|h|m|r|s|[a-z][a-z0-9]+`;

const QUOTED_NAME =
  /“([^”]{2,500})”|"([^"]{2,500})"|「([^」]{2,500})」|`([^`]{2,500})`/gu;
const ENDS_WITH_EXTENSION = new RegExp(
  String.raw`\.(?:${UNQUOTED_EXTENSION_PATTERN})$`,
  "iu"
);
const QUOTED_ENDS_WITH_EXTENSION = /\.[a-z][a-z0-9]*$/iu;

const UNQUOTED_BOUNDARY_CHAR = /[\s，。！？；：、（）,;:!?()[\]]/u;
const NON_TOKEN_CHAR = /[\s"“”「」`<>，。！？；：、（）,;:!?()[\]]/u;
const CLAUSE_BREAK_CHAR = /[，。！？；、（）,;!?\n()[\]]/u;
const URL_TRAILING_PUNCT = /[.,;:!?]/u;

const DIRECT_VERBS = new Set(
  "attach attaching attached send sending sent share sharing shared upload uploading uploaded forward forwarding see check open find here's".split(
    " "
  )
);
const NOUN_LABELS = new Set(
  "file document doc pdf image screenshot photo video audio recording".split(" ")
);
const DETERMINERS = new Set("the this that my our your a an".split(" "));
const RECIPIENTS = new Set("me you him her them us".split(" "));
const CONJUNCTIONS = new Set(["and", "or", "和", "以及", "还有"]);
const COLON_LABEL = /^(?:|file|doc|document|attachment|文件|附件|图片|截图|资料)$/iu;
const LEAD_ENDING =
  /(?:[把发给传看附是]|(?:发|给|传|发给)(?:你|您|我|他|她|大家|一下|个))$/u;

export function normalizeFileName(value: string) {
  return value.normalize("NFC").toLowerCase();
}

export interface FileTarget {
  name: string;
  kind: "quoted" | "file_name";
  start: number;
  end: number;
}

export interface FileMention {
  hasExplicitMention: boolean;
  mentionCount: number;
  targets: FileTarget[];
  spotlightQuery: string | null;
}

interface QuoteSpan {
  openIdx: number;
  closeIdx: number;
  innerStart: number;
  innerEnd: number;
  raw: string;
}

interface TextScan {
  nfc: string;
  quoted: Uint8Array;
  excluded: Uint8Array;
  quoteSpans: QuoteSpan[];
}

function hasMask(mask: Uint8Array, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    if (mask[i]) return true;
  }
  return false;
}

function isWholeExcluded(raw: string): boolean {
  if (!raw) return true;
  if (LINK_WHOLE.test(raw)) return true;
  const noDot = raw.replace(/\.+$/u, "");
  if (!noDot) return true;
  if (WEB_DOMAIN.test(noDot)) return true;
  const email = EMAIL_WHOLE.exec(noDot);
  return email !== null && WEB_DOMAIN.test(email[1]!);
}

function scanText(text: string): TextScan {
  const nfc = text.normalize("NFC");
  const quoted = new Uint8Array(nfc.length);
  const excluded = new Uint8Array(nfc.length);
  const quoteSpans: QuoteSpan[] = [];

  for (const match of nfc.matchAll(QUOTED_NAME)) {
    const openIdx = match.index!;
    const closeIdx = openIdx + match[0].length - 1;
    const innerStart = openIdx + 1;
    const innerEnd = closeIdx;
    for (let i = openIdx; i <= closeIdx; i += 1) quoted[i] = 1;
    quoteSpans.push({
      openIdx,
      closeIdx,
      innerStart,
      innerEnd,
      raw: nfc.slice(innerStart, innerEnd),
    });
  }

  for (const match of nfc.matchAll(URL_ENTITY)) {
    const start = match.index!;
    let end = start + match[0].length;
    if (hasMask(quoted, start, end)) continue;
    while (end > start) {
      const last = nfc[end - 1]!;
      if (URL_TRAILING_PUNCT.test(last)) {
        end -= 1;
        continue;
      }
      if (last === ")") {
        let openCount = 0;
        let closeCount = 0;
        for (let i = start; i < end; i += 1) {
          if (nfc[i] === "(") openCount += 1;
          else if (nfc[i] === ")") closeCount += 1;
        }
        if (closeCount > openCount) {
          end -= 1;
          continue;
        }
      }
      break;
    }
    for (let i = start; i < end; i += 1) excluded[i] = 1;
  }

  for (const match of nfc.matchAll(EMAIL_ENTITY)) {
    const start = match.index!;
    const end = start + match[0].length;
    if (hasMask(quoted, start, end) || hasMask(excluded, start, end)) continue;
    const domain = match[1]!.replace(/\.+$/u, "");
    if (!WEB_DOMAIN.test(domain)) continue;
    let trimmedEnd = end;
    while (trimmedEnd > start && nfc[trimmedEnd - 1] === ".") trimmedEnd -= 1;
    for (let i = start; i < trimmedEnd; i += 1) excluded[i] = 1;
  }

  for (let i = 0; i < nfc.length; ) {
    if (quoted[i] || excluded[i] || NON_TOKEN_CHAR.test(nfc[i]!)) {
      i += 1;
      continue;
    }
    const start = i;
    while (
      i < nfc.length &&
      !quoted[i] &&
      !excluded[i] &&
      !NON_TOKEN_CHAR.test(nfc[i]!)
    ) {
      i += 1;
    }
    let end = i;
    while (end > start && nfc[end - 1] === ".") end -= 1;
    if (end > start && WEB_DOMAIN.test(nfc.slice(start, end))) {
      for (let j = start; j < end; j += 1) excluded[j] = 1;
    }
  }

  return { nfc, quoted, excluded, quoteSpans };
}

function isUnquotedLeft(nfc: string, pos: number): boolean {
  return pos === 0 || UNQUOTED_BOUNDARY_CHAR.test(nfc[pos - 1]!);
}

function isUnquotedRight(nfc: string, end: number): boolean {
  if (end >= nfc.length) return true;
  const ch = nfc[end]!;
  if (UNQUOTED_BOUNDARY_CHAR.test(ch)) return true;
  if (ch === ".") {
    return end + 1 >= nfc.length || !/^[\p{L}\p{N}]/u.test(nfc.slice(end + 1, end + 3));
  }
  return false;
}

function cleanWord(word: string) {
  return word
    .toLowerCase()
    .replace(/’/gu, "'")
    .replace(/[.,;!?]+$/u, "")
    .replace(/^'+|'+$/gu, "");
}

function isUnquotedFileToken(token: string): boolean {
  const dot = token.lastIndexOf(".");
  return (
    dot > 0 && /[^.]/u.test(token.slice(0, dot)) && ENDS_WITH_EXTENSION.test(token)
  );
}

function leadChainAllowedAt(scan: TextScan, pos: number): boolean {
  const { nfc, quoted, excluded } = scan;

  let k = pos - 1;
  while (k >= 0 && /\s/u.test(nfc[k]!)) k -= 1;
  if (k >= 0 && !quoted[k] && !excluded[k] && (nfc[k] === ":" || nfc[k] === "：")) {
    let labelStart = k;
    while (
      labelStart > 0 &&
      !quoted[labelStart - 1] &&
      !excluded[labelStart - 1] &&
      !NON_TOKEN_CHAR.test(nfc[labelStart - 1]!)
    ) {
      labelStart -= 1;
    }
    return COLON_LABEL.test(nfc.slice(labelStart, k));
  }

  let clauseStart = pos;
  while (
    clauseStart > 0 &&
    (quoted[clauseStart - 1] ||
      excluded[clauseStart - 1] ||
      !CLAUSE_BREAK_CHAR.test(nfc[clauseStart - 1]!))
  ) {
    clauseStart -= 1;
  }

  const words: string[] = [];
  let prevWasSkippedOrFile = false;
  for (let i = clauseStart; i < pos; ) {
    if (quoted[i] || excluded[i]) {
      while (i < pos && (quoted[i] || excluded[i])) i += 1;
      prevWasSkippedOrFile = true;
      continue;
    }
    if (NON_TOKEN_CHAR.test(nfc[i]!)) {
      i += 1;
      continue;
    }
    const start = i;
    while (i < pos && !quoted[i] && !excluded[i] && !NON_TOKEN_CHAR.test(nfc[i]!)) {
      i += 1;
    }
    const word = nfc.slice(start, i);
    if (prevWasSkippedOrFile && CONJUNCTIONS.has(cleanWord(word))) {
      words.length = 0;
      prevWasSkippedOrFile = false;
      continue;
    }
    prevWasSkippedOrFile = isUnquotedFileToken(word.replace(/\.+$/u, ""));
    words.push(word);
  }

  if (words.length === 0) return true;
  let argStart = 0;
  let afterVerb = false;
  for (let i = 0; i < words.length; i += 1) {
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
  if (afterVerb && cursor < words.length && RECIPIENTS.has(cleanWord(words[cursor]!)))
    cursor += 1;
  if (cursor < words.length && DETERMINERS.has(cleanWord(words[cursor]!))) cursor += 1;
  if (cursor < words.length && NOUN_LABELS.has(cleanWord(words[cursor]!))) cursor += 1;
  return cursor === words.length;
}

export function parseFileMention(text: string): FileMention {
  const scan = scanText(text);
  const { nfc, quoted, excluded, quoteSpans } = scan;
  const targets: FileTarget[] = [];
  let mentionCount = 0;
  let lastUnquotedMention: string | null = null;

  for (const span of quoteSpans) {
    if (!isWholeExcluded(span.raw) && QUOTED_ENDS_WITH_EXTENSION.test(span.raw)) {
      mentionCount += 1;
      targets.push({
        kind: "quoted",
        name: span.raw.toLowerCase(),
        start: span.innerStart,
        end: span.innerEnd,
      });
    }
  }

  for (let i = 0; i < nfc.length; ) {
    if (quoted[i] || excluded[i] || NON_TOKEN_CHAR.test(nfc[i]!)) {
      i += 1;
      continue;
    }
    const start = i;
    while (
      i < nfc.length &&
      !quoted[i] &&
      !excluded[i] &&
      !NON_TOKEN_CHAR.test(nfc[i]!)
    ) {
      i += 1;
    }
    let end = i;
    while (end > start && nfc[end - 1] === ".") end -= 1;
    if (end <= start) continue;
    const token = nfc.slice(start, end);
    if (!isUnquotedFileToken(token)) continue;
    mentionCount += 1;
    lastUnquotedMention = token.toLowerCase();
    if (
      isUnquotedLeft(nfc, start) &&
      isUnquotedRight(nfc, end) &&
      leadChainAllowedAt(scan, start)
    ) {
      targets.push({
        kind: "file_name",
        name: token.toLowerCase(),
        start,
        end,
      });
    }
  }

  const spotlightQuery =
    targets.length > 0
      ? targets[0]!.name
      : mentionCount === 1
        ? lastUnquotedMention
        : null;
  return {
    hasExplicitMention: mentionCount > 0,
    mentionCount,
    targets,
    spotlightQuery,
  };
}

function findMultiWordSpan(scan: TextScan, diskName: string): boolean {
  const { nfc, quoted, excluded } = scan;
  const lower = nfc.toLowerCase();
  const sameLength = lower.length === nfc.length;
  let lowerToOrig: number[] | null = null;
  if (!sameLength) {
    lowerToOrig = [];
    for (let i = 0; i < nfc.length; i += 1) {
      const piece = nfc[i]!.toLowerCase();
      for (let j = 0; j < piece.length; j += 1) lowerToOrig.push(i);
    }
    lowerToOrig.push(nfc.length);
  }

  for (
    let at = lower.indexOf(diskName);
    at >= 0;
    at = lower.indexOf(diskName, at + 1)
  ) {
    const origStart = sameLength ? at : lowerToOrig![at]!;
    const origEnd = sameLength
      ? at + diskName.length
      : lowerToOrig![at + diskName.length]!;
    if (hasMask(excluded, origStart, origEnd) || hasMask(quoted, origStart, origEnd)) {
      continue;
    }
    if (!isUnquotedLeft(nfc, origStart) || !isUnquotedRight(nfc, origEnd)) continue;
    if (leadChainAllowedAt(scan, origStart)) return true;
  }
  return false;
}

export function fileMatchesTargets(
  fileName: string,
  text: string,
  targets: readonly FileTarget[]
): boolean {
  const diskName = normalizeFileName(fileName);
  if (targets.some((target) => target.name === diskName)) return true;
  if (
    !/\s/u.test(diskName) ||
    isWholeExcluded(diskName) ||
    !isUnquotedFileToken(diskName)
  ) {
    return false;
  }
  return findMultiWordSpan(scanText(text), diskName);
}

export function extractExplicitFileTargets(text: string): FileTarget[] {
  return parseFileMention(text).targets;
}

export function spotlightQueryOf(targets: readonly FileTarget[]): string | null {
  return targets[0]?.name ?? null;
}
