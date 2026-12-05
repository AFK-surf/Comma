// The Markdown syntax every client reads: GFM as marked lexes it, through Incremark's syntax tree (mdast), with what
// replies need on top. Chinese labels such as "**标签：**正文" are bold; `$x$`, `$$x$$` and `\(x\)` are math inline,
// a `$$` or `\[ \]` block is math, and a price such as "$5 or $10" is text; inline HTML stays HTML. `---` under a line
// that is only a web address is a rule, not that address as a heading. A table written without its `| --- |` row is
// still a table.
import {
  MarkedAstBuilder,
  type EngineParserOptions,
  type RootContent,
} from "@incremark/core";
import type {
  MarkedExtension,
  TokenizerExtension,
  TokenizerThis,
  Tokens,
} from "marked";
import { matchBareUrlAt } from "./bareLinks.ts";
import { decodeCharacterReferences } from "./entities.ts";

const CJK_PUNCTUATION = /[\u3001-\u303f\uff01-\uff65]/u;
const CJK_LETTER =
  /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u;

// CommonMark cannot close emphasis after punctuation before a letter, so "**标签：**正文" stays literal. Read a strong
// span whose closing `**` follows CJK punctuation and precedes a CJK letter; every other `**` is marked's own.
const cjkStrong: TokenizerExtension = {
  name: "cjkStrong",
  level: "inline",
  start: (source) => {
    const index = source.indexOf("**");
    return index < 0 ? undefined : index;
  },
  tokenizer(this: TokenizerThis, source) {
    if (source.charCodeAt(0) !== 42 || source.charCodeAt(1) !== 42) return undefined;
    const match = /^\*\*(?![\s*])((?:(?!\*\*)[^\n]|\n(?!\n))+?)\*\*(?!\*)/u.exec(
      source
    );
    if (!match) return undefined;
    const inner = match[1]!;
    if (!CJK_PUNCTUATION.test(inner.at(-1)!)) return undefined;
    if (
      !CJK_LETTER.test(String.fromCodePoint(source.codePointAt(match[0].length) ?? 0))
    )
      return undefined;
    return {
      type: "strong",
      raw: match[0],
      text: inner,
      tokens: this.lexer.inlineTokens(inner),
    };
  },
};

// Brackets or single dollars hold math when what is in them reads as TeX: a command (2+ letters, so JSON escapes such
// as `\n` or `\t` stay text), or a letter's sub- or superscript.
const TEX = /\\[A-Za-z]{2,}|(?:^|[^\w\\])[A-Za-z][_^](?:\{[^}]+\}|[A-Za-z0-9\\])/;

// Bare `[ ... ]` also appears around JSON arrays and quoted data: reject double quotes and unescaped `$`.
const isBareBracketMath = (text: string) =>
  TEX.test(text) && !text.includes('"') && !/(?:^|[^\\])\$/.test(text);

// Inline delimiters are also written around plain prose: two words in a row with no TeX or `=` read as text, anything else as math.
const isInlineTex = (text: string) =>
  TEX.test(text) || text.includes("=") || !/[A-Za-z]{2,}\s+[A-Za-z]{2,}/.test(text);

/** Inline math: `$$x$$`, `\\(x\\)`, or `$x$` opening before no space and closing after no space and before no digit. */
const inlineMath: TokenizerExtension = {
  name: "commaMath",
  level: "inline",
  start: (source) => {
    const dollar = source.indexOf("$");
    const paren = source.indexOf("\\(");
    if (dollar < 0) return paren < 0 ? undefined : paren;
    return paren < 0 || dollar < paren ? dollar : paren;
  },
  tokenizer(source) {
    const c0 = source.charCodeAt(0);
    if (c0 === 92) {
      if (source.charCodeAt(1) !== 40) return undefined;
      const tex = /^\\\(([\s\S]+?)\\\)/.exec(source);
      if (tex && isInlineTex(tex[1]!))
        return {
          type: "commaMath",
          raw: tex[0],
          text: tex[1]!.trim(),
          markup: "\\(\\)",
        };
      return undefined;
    }
    if (c0 !== 36) return undefined;
    if (source.charCodeAt(1) === 36) {
      const display = /^\$\$(?!\$)((?:\\.|[^\\$])+?)\$\$/.exec(source);
      if (display)
        return {
          type: "commaMath",
          raw: display[0],
          text: display[1]!.trim(),
          markup: "$$",
        };
      return undefined;
    }
    const single = /^\$(?![\s$])((?:\\.|[^\\\n$])*?[^\\\s$])\$(?!\d)/.exec(source);
    if (single && isInlineTex(single[1]!))
      return { type: "commaMath", raw: single[0], text: single[1]!, markup: "$" };
    return undefined;
  },
};

/** A math block at the start of `source`: `$$`, `\[ \]` or bare brackets around TeX, on lines of their own. */
function mathBlockAt(source: string) {
  const dollars = /^ {0,3}\$\$([\s\S]+?)\$\$[ \t]*(?:\n+|$)/.exec(source);
  if (dollars) return { raw: dollars[0], text: dollars[1]!.trim() };
  const tex = /^ {0,3}\\\[([\s\S]+?)\\\][ \t]*(?:\n+|$)/.exec(source);
  if (tex) return { raw: tex[0], text: tex[1]!.trim() };
  const bare =
    /^ {0,3}\[[ \t]*\n([\s\S]+?)\n {0,3}\][ \t]*(?:\n+|$)/.exec(source) ??
    /^ {0,3}\[(?!\^)([^\n\]]+)\][ \t]*(?:\n+|$)/.exec(source);
  if (bare && isBareBracketMath(bare[1]!))
    return { raw: bare[0], text: bare[1]!.trim() };
  return undefined;
}

const blockMath: TokenizerExtension = {
  name: "blockMath",
  level: "block",
  // Only where a block begins: a paragraph is cut here, so a line that merely starts with `[` must not be named.
  start: (source) => {
    if (!source.includes("$$") && !source.includes("[")) return undefined;
    for (const line of source.matchAll(/^ {0,3}(?:\$\$|\\?\[)/gm))
      if (mathBlockAt(source.slice(line.index))) return line.index;
    return undefined;
  },
  tokenizer(source) {
    const c0 = source[0];
    if (c0 !== "$" && c0 !== "\\" && c0 !== "[" && c0 !== " ") return undefined;
    const block = mathBlockAt(source);
    return block && { type: "blockMath", ...block };
  },
};

// The last line of a block's text, when it is nothing but a web address.
const ADDRESS_LINE = /(?:^|\n)[ \t]*<?https?:\/\/[^\s<>]+>?[ \t]*$/;

// A digest ends an item with its source address and `---`. CommonMark reads those two lines as a setext heading, so
// the address is drawn as a title. Lines that end in an address alone are a paragraph, and the `---` is left to be
// read as the rule it was written as; `---` under any other line is still its heading.
const addressRule: TokenizerExtension = {
  name: "addressRule",
  level: "block",
  tokenizer(this: TokenizerThis, source) {
    // Only a level-2 setext heading (`---`) under an `http(s)://` address line can match.
    if (!source.includes("\n") || !source.includes("://")) return undefined;
    const { tokenizer } = this.lexer as unknown as {
      tokenizer: {
        hr(source: string): Tokens.Hr | undefined;
        lheading(source: string): Tokens.Heading | undefined;
      };
    };
    // This runs before marked's own rules: a block that opens with a rule, as the next item after a digest's `---`
    // does, is that rule and not the first line of a heading.
    const heading = tokenizer.hr(source) ? undefined : tokenizer.lheading(source);
    if (heading?.depth !== 2 || !ADDRESS_LINE.test(heading.text)) return undefined;
    const raw = heading.raw.replace(/\n[^\n]*\n*$/, "\n");
    return { type: "paragraph", raw, text: heading.text, tokens: heading.tokens };
  },
};

// Models sometimes leave out the `| --- |` row under a table's header, and GFM then reads the rows as one paragraph of
// pipes. Two rows that open and close with `|` and have the same two or more cells are read as that table, the first
// row its header; marked's own table rule reads it with the missing row put back, so the rows after it end where a
// table's would.
const PIPE_ROW = /^ {0,3}\|.*(?<!\\)\|[ \t]*$/;
const DELIMITER_ROW = /^ {0,3}\|?[ \t]*:?-+:?[ \t]*(?:\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*$/;

const cellCount = (row: string) =>
  row
    .trim()
    .slice(1, -1)
    .split(/(?<!\\)\|/).length;

/** Where the header row ends and how many cells it has, when `source` opens with a table missing its `---` row. */
function headerlessTableAt(source: string) {
  const end = source.indexOf("\n");
  if (end < 0) return undefined;
  const header = source.slice(0, end);
  if (!PIPE_ROW.test(header) || DELIMITER_ROW.test(header)) return undefined;
  const nextEnd = source.indexOf("\n", end + 1);
  const next = source.slice(end + 1, nextEnd < 0 ? undefined : nextEnd);
  if (!PIPE_ROW.test(next) || DELIMITER_ROW.test(next)) return undefined;
  const cells = cellCount(header);
  return cells >= 2 && cellCount(next) === cells ? { end, cells } : undefined;
}

const headerlessTable: TokenizerExtension = {
  name: "headerlessTable",
  level: "block",
  // A table cuts a paragraph, as one with its `---` row does.
  start: (source) => {
    if (!source.includes("|")) return undefined;
    for (const line of source.matchAll(/^ {0,3}\|/gm))
      if (headerlessTableAt(source.slice(line.index))) return line.index;
    return undefined;
  },
  tokenizer(this: TokenizerThis, source) {
    if (source.charCodeAt(0) !== 124 && source.charCodeAt(0) !== 32) return undefined;
    const table = headerlessTableAt(source);
    if (!table) return undefined;
    const delimiter = `\n|${" --- |".repeat(table.cells)}`;
    const { tokenizer } = this.lexer as unknown as {
      tokenizer: { table(source: string): Tokens.Table | undefined };
    };
    const token = tokenizer.table(
      source.slice(0, table.end) + delimiter + source.slice(table.end)
    );
    if (!token) return undefined;
    // The source has no `---` row: the token's text leaves it out, so the lexer goes on where the table ends.
    const raw =
      token.raw.slice(0, table.end) + token.raw.slice(table.end + delimiter.length);
    return { ...token, raw };
  },
};

/** `==highlight==`, `++insert++`, `~sub~` and `^sup^`: what the renderers draw beyond GFM. */
const spans: [kind: string, pattern: RegExp][] = [
  ["highlight", /^==(?=[^\s=])((?:\\.|[^\\\n])*?[^\s\\])==/],
  ["insert", /^\+\+(?=[^\s+])((?:\\.|[^\\\n])*?[^\s\\])\+\+/],
  ["subscript", /^~([^~\s\\]+)~(?!~)/],
  ["superscript", /^\^([^^\s\\]+)\^/],
];

const markSpans: TokenizerExtension = {
  name: "commaSpan",
  level: "inline",
  start: (source) => /==|\+\+|~|\^/.exec(source)?.index,
  tokenizer(this: TokenizerThis, source) {
    const c0 = source.charCodeAt(0);
    if (c0 !== 61 && c0 !== 43 && c0 !== 126 && c0 !== 94) return undefined;
    for (const [kind, pattern] of spans) {
      const match = pattern.exec(source);
      if (match)
        return {
          type: "commaSpan",
          raw: match[0],
          kind,
          text: match[1]!,
          tokens: this.lexer.inlineTokens(match[1]!),
        };
    }
    // A lone `~` is text, as in CommonMark: strikethrough takes `~~`, and marked would read "~`code`" as one text run.
    if (source[0] === "~" && source[1] !== "~")
      return { type: "text", raw: "~", text: "~" };
    return undefined;
  },
};

// The builder turns no-break and zero-width spaces into spaces before it reads the text. Hand it stand-ins of the
// same length that it leaves alone, and put the characters back in what it read (`keptSpaces`).
const STAND_INS: Record<string, string> = {
  "\u00A0": "\uE002",
  "\u200B": "\uE003",
  "\u202F": "\uE004",
};
const SPACES: Record<string, string> = Object.fromEntries(
  Object.entries(STAND_INS).map(([space, standIn]) => [standIn, space])
);

/** Whether text read by the builder held a no-break or zero-width space. */
export const hasKeptSpaces = (text: string) => /[\u00A0\u200B\u202F]/.test(text);

/** A value the builder read, with its no-break and zero-width spaces back. */
export const keptSpaces = (value: string) =>
  value.replace(/[\uE002-\uE004]/g, (char) => SPACES[char]!);

// Marked's built-in GFM url rule reads `[^\s<]*` and only backpedals trailing ASCII punctuation, so bare links
// followed by CJK prose, full-width punctuation, backticks, or `)` before CJK swallow the surrounding text.
const bareUrl: TokenizerExtension = {
  name: "bareUrl",
  level: "inline",
  start: (source) => {
    if (!source.includes("://") && !source.includes(".")) return undefined;
    return /(?:https?|ftp):\/\/|www\./i.exec(source)?.index;
  },
  tokenizer(this: TokenizerThis, source) {
    const c0 = source.charCodeAt(0);
    if (c0 !== 104 && c0 !== 72 && c0 !== 119 && c0 !== 87 && c0 !== 102 && c0 !== 70) {
      return undefined;
    }
    if (this.lexer.state.inLink) return undefined;
    const matched = matchBareUrlAt(source);
    if (!matched) return undefined;
    return {
      type: "link",
      raw: matched.raw,
      text: matched.raw,
      href: matched.href,
      tokens: [{ type: "text", raw: matched.raw, text: matched.raw }],
    };
  },
};

type InlineTransform = (tokens: Tokens.Generic[] | undefined) => RootContent[];

/** Builds the syntax tree of Markdown text, as Incremark's parser asks of its builder. */
export class MarkdownAstBuilder extends MarkedAstBuilder {
  constructor(options: EngineParserOptions = {}) {
    super({
      ...options,
      gfm: true,
      math: false,
      plugins: [
        {
          name: "comma",
          type: "marked",
          // The builder reads each of these as one tokenizer, though its types name them marked's extensions.
          marked: {
            extensions: [
              bareUrl,
              inlineMath,
              cjkStrong,
              markSpans,
              blockMath,
              addressRule,
              headerlessTable,
            ] as unknown as MarkedExtension[],
          },
        },
      ],
    });
    // The builder reads every run of inline tokens through its context: read the ones it would turn into text.
    const context = (
      this as unknown as { transformContext: { transformInline: InlineTransform } }
    ).transformContext;
    const transform = context.transformInline;
    context.transformInline = (tokens) => transformInlineList(tokens, transform);
  }

  override parse(text: string) {
    return super.parse(
      hasKeptSpaces(text)
        ? text.replace(/[\u00A0\u200B\u202F]/g, (char) => STAND_INS[char]!)
        : text
    );
  }
}

function transformInlineList(
  tokens: Tokens.Generic[] | undefined,
  transform: InlineTransform
): RootContent[] {
  if (!tokens || tokens.length === 0) return [];
  const out: RootContent[] = [];
  let batchStart = -1;
  const flushBatch = (end: number) => {
    if (batchStart < 0) return;
    const slice =
      batchStart === 0 && end === tokens.length
        ? tokens
        : tokens.slice(batchStart, end);
    const nodes = transform(slice);
    for (let j = 0; j < nodes.length; j++) out.push(nodes[j]!);
    batchStart = -1;
  };
  for (let i = 0; i < tokens.length; i++) {
    const token = tokens[i]!;
    const type = token.type;
    if (type === "text" && !token.tokens) {
      flushBatch(i);
      const rawText = (token.text as string | undefined) ?? "";
      if (rawText.includes("[^")) {
        const nodes = transform([token]);
        for (let j = 0; j < nodes.length; j++) {
          const node = nodes[j]! as { type: string; value?: string };
          if (
            node.type === "text" &&
            typeof node.value === "string" &&
            node.value.includes("&")
          ) {
            node.value = decodeCharacterReferences(node.value);
          }
          out.push(nodes[j]!);
        }
      } else if (rawText.length > 0) {
        out.push({
          type: "text",
          value: rawText.includes("&") ? decodeCharacterReferences(rawText) : rawText,
        } as unknown as RootContent);
      }
      continue;
    }
    if (type === "html") {
      flushBatch(i);
      out.push({ type: "html", value: token.raw } as unknown as RootContent);
      continue;
    }
    if (type === "commaMath") {
      flushBatch(i);
      out.push({
        type: "inlineMath",
        value: token.text as string,
        data: { markup: token.markup as string },
      } as unknown as RootContent);
      continue;
    }
    if (type === "commaSpan") {
      flushBatch(i);
      out.push({
        type: token.kind as string,
        children: transformInlineList(
          token.tokens as Tokens.Generic[] | undefined,
          transform
        ),
      } as unknown as RootContent);
      continue;
    }
    if (batchStart < 0) batchStart = i;
  }
  flushBatch(tokens.length);
  return out;
}
