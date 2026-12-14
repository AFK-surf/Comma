export type OrderedListNewlineEdit =
  | { kind: "continue"; insertText: string }
  | { kind: "exit"; deleteStart: number; deleteEnd: number };

const ORDERED_LIST_PREFIX_RE = /^([ \t]*)(\d{1,9})\. (.*)$/;
const BLANK_LINE_RE = /^[ \t]*$/;

/**
 * Computes the plain-text ordered-list edit for a newline at `[start, end]`,
 * or `null` when the caret is not on an ordered-list item line.
 */
export function getOrderedListNewlineEdit(
  text: string,
  start: number,
  end: number
): OrderedListNewlineEdit | null {
  const from = Math.max(0, Math.min(start, end, text.length));
  const to = Math.max(0, Math.min(Math.max(start, end), text.length));

  const prevNewline = from > 0 ? text.lastIndexOf("\n", from - 1) : -1;
  const lineStart = prevNewline === -1 ? 0 : prevNewline + 1;
  const nextNewline = text.indexOf("\n", to);
  const lineEnd = nextNewline === -1 ? text.length : nextNewline;

  const before = text.slice(lineStart, from);
  const match = ORDERED_LIST_PREFIX_RE.exec(before);
  if (!match) return null;

  const indent = match[1]!;
  const numStr = match[2]!;
  const itemBefore = match[3]!;
  const after = text.slice(to, lineEnd);

  if (from === to && BLANK_LINE_RE.test(itemBefore) && BLANK_LINE_RE.test(after)) {
    return { kind: "exit", deleteStart: lineStart, deleteEnd: lineEnd };
  }

  const nextNum = Number.parseInt(numStr, 10) + 1;
  return { kind: "continue", insertText: `\n${indent}${nextNum}. ` };
}
