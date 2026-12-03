// What the captions show of a turn's words. Speech models often write Chinese and Japanese with ASCII punctuation
// (`位置,现在`, `天气.`); next to those scripts the captions use the full-width marks (`位置，现在`, `天气。`), and drop
// the spaces around them. Numbers (`1,000`, `20.5`, `10:30`), URLs and Latin text keep theirs.

const FULL_WIDTH: Readonly<Record<string, string>> = {
  ",": "，",
  ".": "。",
  "?": "？",
  "!": "！",
  ":": "：",
  ";": "；",
};

// Han, kana, CJK symbols and punctuation, and full-width forms.
const CJK =
  /[\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uff00-\uffef]/u;
const DIGIT = /[0-9]/;
const LATIN_OR_DIGIT = /[A-Za-z0-9]/;

const isCjk = (char: string | undefined) => char !== undefined && CJK.test(char);
const isDigit = (char: string | undefined) => char !== undefined && DIGIT.test(char);

/** `text` with ASCII punctuation next to Chinese or Japanese turned full-width. */
export function captionText(text: string): string {
  if (!CJK.test(text)) return text;
  const chars = Array.from(text);
  let out = "";
  for (let i = 0; i < chars.length; i += 1) {
    const char = chars[i]!;
    const mark = FULL_WIDTH[char];
    if (!mark) {
      out += char;
      continue;
    }
    // A run of dots after Chinese is an ellipsis.
    let run = 1;
    if (char === ".") while (chars[i + run] === ".") run += 1;
    let before = out.length;
    while (before > 0 && out[before - 1] === " ") before -= 1;
    const prev = out[before - 1];
    let after = i + run;
    while (chars[after] === " ") after += 1;
    const next = chars[after];
    if (char === "." && run >= 3 && isCjk(prev)) {
      out = out.slice(0, before) + "……";
      i = after - 1;
      continue;
    }
    if (run > 1 || !fullWidthHere(char, prev, next)) {
      out += char;
      continue;
    }
    out = out.slice(0, before) + mark;
    i = after - 1;
  }
  return out;
}

function fullWidthHere(
  char: string,
  prev: string | undefined,
  next: string | undefined
) {
  switch (char) {
    case ".":
      // A sentence's end: after Chinese, or after a number that Chinese follows (not a decimal or a domain).
      if (next !== undefined && LATIN_OR_DIGIT.test(next)) return false;
      return isCjk(prev) || (isDigit(prev) && isCjk(next));
    case ",":
    case ":":
    case ";":
      return (isCjk(prev) || isCjk(next)) && !(isDigit(prev) && isDigit(next));
    default:
      return isCjk(prev) || isCjk(next);
  }
}
