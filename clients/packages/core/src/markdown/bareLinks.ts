// Bare web addresses in Markdown and plain text: a bare URL contains only ASCII URL characters
// (`[A-Za-z0-9\-._~:/?#[\]@!$&'()*+,;=%]`), so it stops at whitespace or any non-ASCII character
// (CJK text, full-width punctuation such as `）` `，` `。`), and gives back trailing sentence
// punctuation, HTML character entities (`&gt;`), and unmatched closing brackets (`)` / `]`).
// Explicit Markdown `[label](url)` and `<url>` still support any characters the parser allows.

const SCHEME_URL =
  /^(?:https?|ftp):\/\/(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9-]+)*|\[[0-9A-Fa-f:]+\])[A-Za-z0-9\-._~:/?#[\]@!$&'()*+,;=%]*/i;
const WWW_URL =
  /^www\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9-]+)*[A-Za-z0-9\-._~:/?#[\]@!$&'()*+,;=%]*/;
const ANY_HTTP_URL =
  /(?<![A-Za-z0-9])https?:\/\/(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9-]+)*|\[[0-9A-Fa-f:]+\])[A-Za-z0-9\-._~:/?#[\]@!$&'()*+,;=%]*/gi;

const COMPLETE_ENTITY = /^&(?:[A-Za-z0-9]+|#\d+|#x[0-9A-Fa-f]+);$/;
const TRAILING_PUNCTUATION = ".,:;!?'*_~";

export type BareUrlMatch = {
  start: number;
  end: number;
  raw: string;
  href: string;
};

/**
 * Matches a bare URL at the start of `source` (including `http://`, `https://`, `ftp://`, and `www.`).
 * Returns `undefined` when `source` does not start with a bare URL host.
 */
export function matchBareUrlAt(
  source: string
): { raw: string; href: string } | undefined {
  const match = SCHEME_URL.exec(source) ?? WWW_URL.exec(source);
  if (!match) return undefined;
  const raw = trimBareUrl(match[0]);
  if (!raw) return undefined;
  const href = raw.startsWith("www.") ? `http://${raw}` : raw;
  return { raw, href };
}

/**
 * Finds all bare `http://` and `https://` URLs in plain `text`, stopping at whitespace or
 * non-ASCII boundaries and trimming trailing punctuation and unmatched closing brackets.
 */
export function findBareHttpUrls(text: string): BareUrlMatch[] {
  const matches: BareUrlMatch[] = [];
  ANY_HTTP_URL.lastIndex = 0;
  for (const match of text.matchAll(ANY_HTTP_URL)) {
    const raw = trimBareUrl(match[0]);
    if (!raw) continue;
    matches.push({
      start: match.index,
      end: match.index + raw.length,
      raw,
      href: raw,
    });
  }
  return matches;
}

function trimBareUrl(address: string): string {
  // Count bracket excess once up front; trailing punctuation and entities never contain
  // brackets, so stripping from the tail in reverse stays O(n).
  let parenExcess = 0;
  let bracketExcess = 0;
  for (let i = 0; i < address.length; i += 1) {
    const ch = address.charCodeAt(i);
    if (ch === 40 /* ( */) parenExcess -= 1;
    else if (ch === 41 /* ) */) parenExcess += 1;
    else if (ch === 91 /* [ */) bracketExcess -= 1;
    else if (ch === 93 /* ] */) bracketExcess += 1;
  }

  let end = address.length;
  while (end > 0) {
    // Strip complete HTML character references (`&gt;`) before single trailing punctuation (`;`)
    // so `https://x.test/a&gt;` gives back `&gt;` intact instead of leaving `&gt` in the link.
    const entityLen = trailingEntityLength(address, end);
    if (entityLen > 0) {
      end -= entityLen;
      continue;
    }
    const last = address[end - 1]!;
    if (TRAILING_PUNCTUATION.includes(last)) {
      end -= 1;
      continue;
    }
    if (last === ")" && parenExcess > 0) {
      end -= 1;
      parenExcess -= 1;
      continue;
    }
    if (last === "]" && bracketExcess > 0) {
      end -= 1;
      bracketExcess -= 1;
      continue;
    }
    break;
  }
  return address.slice(0, end);
}

function trailingEntityLength(text: string, end: number): number {
  if (end < 3 || text.charCodeAt(end - 1) !== 59 /* ; */) return 0;
  const minStart = Math.max(0, end - 40);
  for (let i = end - 2; i >= minStart; i -= 1) {
    const ch = text.charCodeAt(i);
    if (ch === 38 /* & */) {
      return COMPLETE_ENTITY.test(text.slice(i, end)) ? end - i : 0;
    }
    const isBody =
      (ch >= 48 && ch <= 57) ||
      (ch >= 65 && ch <= 90) ||
      (ch >= 97 && ch <= 122) ||
      ch === 35; // #
    if (!isBody) return 0;
  }
  return 0;
}
