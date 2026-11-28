import { findBareHttpUrls } from "@comma/core/markdown";
import type { ReactNode } from "react";
import { getMarkdown } from "stream-markdown-parser";

// Block lexer only (for fenced/indented code boundaries in plain text).
const markdown = getMarkdown("comma-plain-text-links");
type Range = { start: number; end: number };

function literalRanges(text: string): Range[] {
  const ranges: Range[] = [];
  const lines = [0];
  for (const match of text.matchAll(/\r\n|\r|\n/g)) {
    lines.push(match.index + match[0].length);
  }
  // Only block boundaries are needed here. Inline parsing would recognize URLs
  // and render syntax that this plain-text surface must preserve verbatim.
  const tokens: ReturnType<typeof markdown.parse> = [];
  const normalized = text.replace(/\r\n?/g, "\n").replaceAll("\0", "\uFFFD");
  markdown.block.parse(normalized, markdown, {}, tokens);
  for (const token of tokens) {
    if ((token.type === "fence" || token.type === "code_block") && token.map) {
      ranges.push({
        start: lines[token.map[0]] ?? 0,
        end: lines[token.map[1]] ?? text.length,
      });
    }
  }
  // Match equal-length backtick runs, including multiline code spans. Precompute
  // the next matching delimiter so unmatched runs cannot cause quadratic work.
  const ticks = [...text.matchAll(/`+/g)];
  const next = new Map<number, number>();
  const closing = new Map<number, number>();
  for (let index = ticks.length - 1; index >= 0; index--) {
    const length = ticks[index]![0].length;
    const close = next.get(length);
    if (close !== undefined) closing.set(index, close);
    next.set(length, index);
  }
  for (let index = 0; index < ticks.length; index++) {
    const close = closing.get(index);
    if (close === undefined) continue;
    ranges.push({
      start: ticks[index]!.index,
      end: ticks[close]!.index + ticks[close]![0].length,
    });
    index = close;
  }
  return ranges.toSorted((a, b) => a.start - b.start);
}

/** Add links only. Preserve every source character, including Markdown syntax. */
export function plainTextWithLinks(text: string): ReactNode | undefined {
  if (!/https?:\/\//i.test(text)) return undefined;
  const matches = findBareHttpUrls(text);
  if (matches.length === 0) return undefined;
  const ranges = literalRanges(text);
  const content: ReactNode[] = [];
  let offset = 0;
  let rangeIndex = 0;
  for (const match of matches) {
    while (rangeIndex < ranges.length && ranges[rangeIndex]!.end <= match.start)
      rangeIndex++;
    if (ranges[rangeIndex] && ranges[rangeIndex]!.start < match.end) continue;
    const href = match.href;
    // URL recognition is not the navigation authority. Permit only HTTP(S), and
    // render a React anchor so message text can never create HTML or handlers.
    try {
      const url = new URL(href);
      if (url.protocol !== "http:" && url.protocol !== "https:") continue;
    } catch {
      continue;
    }
    content.push(text.slice(offset, match.start));
    content.push(
      <a
        className="markdown-stream-link font-medium text-markdown-text-link"
        href={href}
        key={match.start}
        rel="noopener noreferrer"
        target="_blank"
      >
        {match.raw}
      </a>
    );
    offset = match.end;
  }
  if (offset === 0) return undefined;
  content.push(text.slice(offset));
  return content;
}
