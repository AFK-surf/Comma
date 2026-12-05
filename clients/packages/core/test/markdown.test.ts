import { describe, expect, it } from "vitest";
import {
  documentNodes,
  draftMarkdown,
  findBareHttpUrls,
  fromMarkdownTree,
  IncrementalMarkdown,
  isCodeBlockOnly,
  messageMarkdown,
  toMarkdownTree,
} from "../src/markdown/index.ts";

const treeOf = (text: string) =>
  toMarkdownTree(documentNodes([{ type: "markdown", text }]));

const reply = [
  "## Plan",
  "",
  "**Ship** it, see [the PR](https://x.test/1) and `make test`.",
  "",
  "1. one",
  "2. two",
  "   - nested",
  "",
  "| a | b |",
  "|:--|--:|",
  "| 1 | 2 |",
  "",
  "```ts",
  "const a = 1;",
  "```",
  "",
  "math $a^2$ and",
  "",
  "$$",
  "x^2",
  "$$",
].join("\n");

describe("a chat message's Markdown", () => {
  it("makes code that is nothing but a web address a link, and no other code", () => {
    const address = "https://a.mguide.jp/0/mappaexpo?dp=4259";
    expect(treeOf(`打开 \`${address}\` 看看`)).toEqual([
      [
        "p",
        ["打开 ", ["a", [["code", { code: address }]], { href: address }], " 看看"],
      ],
    ]);
    for (const code of [
      "make test",
      "curl https://x.test",
      "https://x.test/<id>",
      "https://{host}/a",
      "ftp://x.test",
    ])
      expect(treeOf(`\`${code}\``)).toEqual([["p", [["code", { code }]]]]);
  });

  it("is the parsed document as a tree about as long as its text, read back as the parser's nodes", () => {
    const tree = messageMarkdown([{ kind: "markdown", text: reply }]);
    expect(tree[0]).toEqual(["h", ["Plan"], { level: 2 }]);
    expect(tree[1]).toEqual([
      "p",
      [
        ["b", ["Ship"]],
        " it, see ",
        ["a", ["the PR"], { href: "https://x.test/1" }],
        " and ",
        ["code", { code: "make test" }],
        ".",
      ],
    ]);
    expect(tree.map((node) => (typeof node === "string" ? "text" : node[0]))).toEqual([
      "h",
      "p",
      "list",
      "table",
      "pre",
      "p",
      "mathblock",
    ]);
    // This reply is all markup; a reply in words is a tree about as long as its text.
    expect(JSON.stringify(tree).length).toBeLessThan(reply.length * 3.5);
    const words =
      "I checked the three dashboards this morning. Two of them show the drop **after** the deploy, " +
      "the third one before it, so the deploy is not the cause.\n\nI'd look at the cache next: " +
      "its hit rate fell from 92% to 61% at 09:40, the same minute the errors started.";
    expect(
      JSON.stringify(messageMarkdown([{ kind: "markdown", text: words }])).length
    ).toBeLessThan(words.length * 1.15);

    // Read back, the nodes are the parser's again: the same tree once more.
    const nodes = fromMarkdownTree(tree);
    expect(toMarkdownTree(nodes)).toEqual(tree);
    expect(toMarkdownTree(documentNodes([{ type: "markdown", text: reply }]))).toEqual(
      tree
    );
  });

  it("puts a Task chip in its place in the text, and a card as a block of its own", () => {
    const tree = messageMarkdown([
      { kind: "markdown", text: "Started " },
      {
        kind: "inline-task",
        task: { conversationId: "t1", title: "Weekly", unavailable: false },
      },
      { kind: "markdown", text: " for you.\n\n" },
      {
        kind: "dynamic-ui",
        uiRef: "weather",
        contentId: "c".repeat(32),
        messageId: "m",
        conversationId: "c",
        attachmentIndex: 0,
        version: 1,
        summary: "Sunny",
      } as never,
    ]);
    expect(tree).toEqual([
      ["p", ["Started ", ["comma-inline", { key: "element-1" }], " for you."]],
      ["comma-inline", { key: "element-3" }],
    ]);
  });

  it("is parsed as a reply streams in, the same as parsing the whole of it, its open blocks marked", () => {
    const words = [
      "## Plan\n\n",
      "First step done.\n\n",
      "```ts\nconst a",
      " = 1;\n```\n\n",
      "Next: tests.",
    ];
    let text = "";
    let tree: ReturnType<typeof draftMarkdown> = [];
    for (const piece of words) {
      text += piece;
      tree = draftMarkdown("draft-1", text, false);
      // The same text gives the same tree back.
      expect(draftMarkdown("draft-1", text, false)).toBe(tree);
      if (piece.startsWith("```ts"))
        expect(JSON.stringify(tree)).toContain('"loading":true');
    }
    const whole = toMarkdownTree(documentNodes([{ type: "markdown", text }]));
    expect(draftMarkdown("draft-1", text, true)).toEqual(whole);
  });

  it("keeps settled block identities across draftMarkdown and fromMarkdownTree while streaming", () => {
    const t1 = draftMarkdown(
      "draft-identity",
      "## Title\n\nFirst settled paragraph.\n\nSecond ",
      false
    );
    const t2 = draftMarkdown(
      "draft-identity",
      "## Title\n\nFirst settled paragraph.\n\nSecond paragraph grows.",
      false
    );
    expect(t2[0]).toBe(t1[0]);
    expect(t2[1]).toBe(t1[1]);
    const n1 = fromMarkdownTree(t1);
    const n2 = fromMarkdownTree(t2);
    expect(n2[0]).toBe(n1[0]);
    expect(n2[1]).toBe(n1[1]);
  });

  it("keeps the blocks that settled while a reply streams, and reads what is still open as closed", () => {
    const parser = new IncrementalMarkdown();
    const first = parser.parse({ content: "## Plan\n\nFirst **step", final: false });
    expect(toMarkdownTree(first)).toEqual([
      ["h", ["Plan"], { level: 2 }],
      ["p", ["First ", ["b", ["step"]]]],
    ]);
    const next = parser.parse({
      content: "## Plan\n\nFirst **step** done, see [the PR](https://x.test/1",
      final: false,
    });
    // The settled heading is the same node: it was not parsed again.
    expect(next[0]).toBe(first[0]);
    expect(toMarkdownTree(next)[1]).toEqual([
      "p",
      [
        "First ",
        ["b", ["step"]],
        " done, see ",
        ["a", ["the PR"], { href: "https://x.test/1", loading: true }],
      ],
    ]);
    // An image whose address still streams is not loaded from the part that came.
    const image = parser.parse({
      content: "A preview follows.\n\n![Local preview](http://1",
      final: false,
    });
    expect(JSON.stringify(image.at(-1))).toContain('"loading":true');
    expect(JSON.stringify(image.at(-1))).toContain('"type":"image"');
    expect(toMarkdownTree(parser.parse({ content: "$$\nx^2", final: false }))).toEqual([
      ["mathblock", { content: "x^2", markup: "$$", loading: true }],
    ]);
  });
});

describe("a message that is only a code block", () => {
  it("is one code block and nothing else", () => {
    expect(isCodeBlockOnly(treeOf("```text\nmake\n```\n"))).toBe(true);
    expect(isCodeBlockOnly(treeOf("```mermaid\ngraph TD\n```"))).toBe(true);
    expect(isCodeBlockOnly(treeOf("Run this:\n\n```sh\nmake\n```"))).toBe(false);
    expect(isCodeBlockOnly(treeOf("`make`"))).toBe(false);
    expect(isCodeBlockOnly(treeOf(""))).toBe(false);
  });
});

const link = (href: string) => ["a", [href], { href }];
const row = (cells: string[], header = false) => [
  "tr",
  cells.map((cell) => [
    "td",
    cell ? [cell] : [],
    header ? { header: true, align: "left" } : { align: "left" },
  ]),
];

describe("the Markdown syntax", () => {
  it("reads a footnote definition still streaming as no formula, and the whole one as the footnote", () => {
    const initial = [
      "Read the supporting detail[^detail].",
      "",
      "```js",
      "const ready = true;",
      "```",
      "",
      "[^detail]",
    ].join("\n");
    const parser = new IncrementalMarkdown();
    for (let end = initial.indexOf("[^detail]\n") + 1; end <= initial.length; end += 1)
      expect(
        JSON.stringify(
          toMarkdownTree(parser.parse({ content: initial.slice(0, end), final: false }))
        )
      ).not.toMatch(/"math/);
    const complete = `${initial}: This is the supporting footnote.\n\n`;
    const tree = toMarkdownTree(parser.parse({ content: complete, final: true }));
    expect(JSON.stringify(tree)).not.toMatch(/"math/);
    expect(tree.at(-1)).toEqual([
      "footnote",
      [
        [
          "p",
          ["This is the supporting footnote.", ["footnote_anchor", { id: "detail" }]],
        ],
      ],
      { id: "detail" },
    ]);
  });

  it("bolds a Chinese label whose closing ** follows its punctuation, and leaves other ** to CommonMark", () => {
    expect(treeOf("- **做什么：**它是模型。\n- **「标签」**正文 **标签：**𠀀")).toEqual(
      [
        [
          "list",
          [
            ["li", [["p", [["b", ["做什么："]], "它是模型。"]]]],
            ["li", [["p", [["b", ["「标签」"]], "正文 ", ["b", ["标签："]], "𠀀"]]]],
          ],
        ],
      ]
    );
    for (const literal of [
      "**Label:**text",
      "**标签：**English",
      "*标签：*正文",
      "标签：**正文",
    ])
      expect(treeOf(literal)).toEqual([["p", [literal]]]);
    expect(treeOf("`**标签：**正文`")).toEqual([
      ["p", [["code", { code: "**标签：**正文" }]]],
    ]);
  });

  it("reads $, $$ and TeX math, and a price as text", () => {
    expect(treeOf("$a^2$ and $$b$$ and \\(c\\); costs $5 or $10")).toEqual([
      [
        "p",
        [
          ["math", { content: "a^2", markup: "$" }],
          " and ",
          ["math", { content: "b", markup: "$$" }],
          " and ",
          ["math", { content: "c", markup: "\\(\\)" }],
          "; costs $5 or $10",
        ],
      ],
    ]);
    expect(treeOf("\\[\nx^2\n\\]\n\n[y_1]\n\n[guide]")).toEqual([
      ["mathblock", { content: "x^2", markup: "\\[\\]" }],
      ["mathblock", { content: "y_1", markup: "[]" }],
      ["p", ["[guide]"]],
    ]);
  });

  it("keeps bare-bracket JSON arrays, string escapes, and dollar literals as text, not display math", () => {
    const jsonLines = [
      '[{"text":"新增事件：cft_buy\\n\\n$pageview 正常","type":"text"}]',
      '[{"text":"x_1","type":"text"}]',
      '[{"expr":"\\alpha"}]',
      '["a\\nb", "c"]',
      "[line1\\n line2]",
      "[line1\\n\\n中文]",
      "[cost $5 + x_1]",
      '[\n{"text":"x_1"}\n]',
    ];
    for (const line of jsonLines) {
      const tree = treeOf(line);
      expect(JSON.stringify(tree)).not.toMatch(/"math/);
      expect(tree).toEqual([["p", [line]]]);
    }
    expect(treeOf("[y_1 = \\frac{1}{n}\\sum_{i=1}^{n} x_i]")).toEqual([
      ["mathblock", { content: "y_1 = \\frac{1}{n}\\sum_{i=1}^{n} x_i", markup: "[]" }],
    ]);
    expect(treeOf("[\n  \\sum_{i=1}^n i = \\frac{n(n+1)}{2}\n]")).toEqual([
      ["mathblock", { content: "\\sum_{i=1}^n i = \\frac{n(n+1)}{2}", markup: "[]" }],
    ]);
  });

  it("keeps prose between \\( \\) or $ $ as text, and formulas there as math", () => {
    expect(treeOf("PR #4243 \\(Task next/previous navigation\\)")).toEqual([
      ["p", ["PR #4243 (Task next/previous navigation)"]],
    ]);
    expect(treeOf("$Task next/previous navigation$")).toEqual([
      ["p", ["$Task next/previous navigation$"]],
    ]);
    expect(treeOf("\\(see the docs\\) and $see the docs$")).toEqual([
      ["p", ["(see the docs) and $see the docs$"]],
    ]);
    for (const tex of [
      "x",
      "n+1",
      "x > 0",
      "O(n)",
      "f'(x)",
      "10^6",
      "2^{10}",
      "a and b",
      "\\alpha",
      "\\text{if } x > 0",
      "v = speed of light",
    ])
      expect([treeOf(`\\(${tex}\\)`), treeOf(`$${tex}$`)]).toEqual([
        [["p", [["math", { content: tex, markup: "\\(\\)" }]]]],
        [["p", [["math", { content: tex, markup: "$" }]]]],
      ]);
  });

  it("reads --- under a line that is only a web address as a rule, and under a title as its heading", () => {
    const digest =
      "#general：等你回一句。\nhttps://x.test/archives/C1/p1?thread_ts=1.2&cid=C1\n---\n" +
      "#app：可忽略。\nhttps://x.test/archives/C2/p2\n---\n#ops：已处理。";
    const read = [
      ["p", ["#general：等你回一句。"]],
      ["p", [link("https://x.test/archives/C1/p1?thread_ts=1.2&cid=C1")]],
      ["hr"],
      ["p", ["#app：可忽略。"]],
      ["p", [link("https://x.test/archives/C2/p2")]],
      ["hr"],
      ["p", ["#ops：已处理。"]],
    ];
    expect(treeOf(digest)).toEqual(read);
    // The same while it streams in: the address is no heading before its rule is whole, nor after.
    let text = "";
    for (const piece of digest.split(/(?<=\n)/)) {
      text += piece;
      expect(JSON.stringify(draftMarkdown("draft-rule", text, false))).not.toContain(
        '"h"'
      );
    }
    expect(draftMarkdown("draft-rule", digest, true)).toEqual(read);
    expect(treeOf("See below\nhttps://x.test/a\n---\nNext.")).toEqual([
      ["p", ["See below\n", link("https://x.test/a")]],
      ["hr"],
      ["p", ["Next."]],
    ]);
    expect(treeOf("---\nhttps://x.test/a\n---\nNext.")).toEqual([
      ["hr"],
      ["p", [link("https://x.test/a")]],
      ["hr"],
      ["p", ["Next."]],
    ]);
    expect(treeOf("Heading\n---\n\nBody.")).toEqual([
      ["h", ["Heading"], { level: 2 }],
      ["p", ["Body."]],
    ]);
  });

  it("reads a table written without its --- row as that table, its first row the header", () => {
    // A reply as a model wrote it: the rows under the header, no `| --- |` row.
    const written =
      "Quest 3 是 515 克。\n\n| | Quest 3 | PICO Space Pro |\n| 重量 | 515g | 264g + 390g |\n" +
      "| 刷新率 | 72/90/120Hz | 90Hz |\n\n简单说：Quest 3 继续用。";
    const read = [
      ["p", ["Quest 3 是 515 克。"]],
      [
        "table",
        [
          row(["", "Quest 3", "PICO Space Pro"], true),
          row(["重量", "515g", "264g + 390g"]),
          row(["刷新率", "72/90/120Hz", "90Hz"]),
        ],
      ],
      ["p", ["简单说：Quest 3 继续用。"]],
    ];
    expect(treeOf(written)).toEqual(read);
    let text = "";
    for (const piece of written.split(/(?<=\n)/)) {
      text += piece;
      draftMarkdown("draft-table", text, false);
    }
    expect(draftMarkdown("draft-table", written, true)).toEqual(read);
    // It ends a paragraph, as a table with its --- row does.
    expect(treeOf("对比如下：\n| a | b |\n| 1 | 2 |")).toEqual([
      ["p", ["对比如下："]],
      ["table", [row(["a", "b"], true), row(["1", "2"])]],
    ]);
    // One cell a row, rows of different cells, and code stay as written.
    expect(treeOf("| a |\n| b |")).toEqual([["p", ["| a |\n| b |"]]]);
    expect(treeOf("| a | b |\n| 1 | 2 | 3 |")).toEqual([
      ["p", ["| a | b |\n| 1 | 2 | 3 |"]],
    ]);
    expect(treeOf("```\n| a | b |\n| 1 | 2 |\n```")).toEqual([
      ["pre", { code: "| a | b |\n| 1 | 2 |\n" }],
    ]);
  });

  it("links references and footnotes defined after them, and reads character references and inline HTML", () => {
    expect(
      treeOf(
        "See [the guide][g] and a note[^n].\n\n[g]: https://x.test/g\n\n[^n]: Detail."
      )
    ).toEqual([
      [
        "p",
        [
          "See ",
          ["a", ["the guide"], { href: "https://x.test/g" }],
          " and a note",
          ["footnote_reference", { id: "n" }],
          ".",
        ],
      ],
      ["footnote", [["p", ["Detail.", ["footnote_anchor", { id: "n" }]]]], { id: "n" }],
    ]);
    expect(treeOf("a &amp; b<br>press <kbd>K</kbd>")).toEqual([
      [
        "p",
        [
          "a & b",
          ["br"],
          "press ",
          [
            "html_inline",
            ["K"],
            { tag: "kbd", content: "<kbd>K</kbd>", raw: "<kbd>K</kbd>" },
          ],
        ],
      ],
    ]);
  });

  it("stops bare web addresses at CJK text, full-width punctuation, backticks, and unmatched closing brackets", () => {
    expect(
      treeOf("#5817 (https://github.com/AFK-surf/Cue/pull/5817)已通过全部 CI 检查")
    ).toEqual([
      [
        "p",
        [
          "#5817 (",
          link("https://github.com/AFK-surf/Cue/pull/5817"),
          ")已通过全部 CI 检查",
        ],
      ],
    ]);
    expect(treeOf("（https://x.test/1）已改，再看https://x.test/2(a)的说明。")).toEqual(
      [
        [
          "p",
          [
            "（",
            link("https://x.test/1"),
            "）已改，再看",
            link("https://x.test/2(a)"),
            "的说明。",
          ],
        ],
      ]
    );
    expect(
      treeOf("[https://x.test/1]说明 https://x.test/2`code` www.x.test/3)中文")
    ).toEqual([
      [
        "p",
        [
          "[",
          link("https://x.test/1"),
          "]说明 ",
          link("https://x.test/2"),
          ["code", { code: "code" }],
          " ",
          ["a", ["www.x.test/3"], { href: "http://www.x.test/3" }],
          ")中文",
        ],
      ],
    ]);
    expect(
      treeOf(
        "[中文](https://x.test/中文)和<https://x.test/路径>及[https://x.test/a](https://x.test/b)"
      )
    ).toEqual([
      [
        "p",
        [
          ["a", ["中文"], { href: "https://x.test/%E4%B8%AD%E6%96%87" }],
          "和",
          ["a", ["https://x.test/路径"], { href: "https://x.test/%E8%B7%AF%E5%BE%84" }],
          "及",
          ["a", ["https://x.test/a"], { href: "https://x.test/b" }],
        ],
      ],
    ]);
    expect(
      draftMarkdown(
        "draft-bare-url",
        "#5817 (https://github.com/AFK-surf/Cue/pull/5817)已通过全部",
        false
      )
    ).toEqual([
      [
        "p",
        ["#5817 (", link("https://github.com/AFK-surf/Cue/pull/5817"), ")已通过全部"],
      ],
    ]);
    expect(treeOf("https://example.com/中文?q=1")).toEqual([
      ["p", [link("https://example.com/"), "中文?q=1"]],
    ]);
    expect(treeOf("https://x.test/a&gt;")).toEqual([
      ["p", [link("https://x.test/a"), ">"]],
    ]);
    expect(
      treeOf(
        "https://x.test/a&gt;. (https://x.test/b&quot;), https://x.test/c&#39;! https://x.test/d?x=1&y=2;"
      )
    ).toEqual([
      [
        "p",
        [
          link("https://x.test/a"),
          ">. (",
          link("https://x.test/b"),
          '"), ',
          link("https://x.test/c"),
          "'! ",
          link("https://x.test/d?x=1&y=2"),
          ";",
        ],
      ],
    ]);
    const entityInput = "https://x.test/a&gt;.";
    expect(findBareHttpUrls(entityInput)).toEqual([
      { start: 0, end: 16, raw: "https://x.test/a", href: "https://x.test/a" },
    ]);
    expect(entityInput.slice(16)).toBe("&gt;.");

    const trailingParens = ")".repeat(20_000);
    const longTail = `https://x.test/${trailingParens}`;
    expect(findBareHttpUrls(longTail)).toEqual([
      { start: 0, end: 15, raw: "https://x.test/", href: "https://x.test/" },
    ]);
    expect(treeOf(longTail)).toEqual([
      ["p", [link("https://x.test/"), trailingParens]],
    ]);
  });
});
