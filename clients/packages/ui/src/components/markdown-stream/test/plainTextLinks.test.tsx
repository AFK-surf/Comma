import { describe, expect, it } from "vitest";
import { render, screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { plainTextWithLinks } from "../plainTextLinks";

function check(text: string, hrefs: string[]) {
  const { container } = render(<span>{plainTextWithLinks(text) ?? text}</span>);
  expect(container.textContent).toBe(text);
  expect(
    screen.queryAllByRole("link").map((link) => link.getAttribute("href"))
  ).toEqual(hrefs);
  expect(container.querySelector("a a")).toBeNull();
  return container;
}

function childTexts(container: HTMLElement) {
  return Array.from(container.firstElementChild?.childNodes ?? []).map(
    (node) => node.textContent
  );
}

describe("plainTextWithLinks", () => {
  it.each(
    [
      {
        name: "stops bare URLs before CJK text and punctuation while preserving encoded paths and balanced parentheses",
        text: "查看（https://example.com/%E4%B8%AD%E6%96%87?q=1&b=2#part），再看 https://example.org/a(b).",
        hrefs: [
          "https://example.com/%E4%B8%AD%E6%96%87?q=1&b=2#part",
          "https://example.org/a(b)",
        ],
      },
      {
        name: "separates bare URLs adjacent to CJK prose and closing brackets",
        text: "#5817 (https://github.com/AFK-surf/Cue/pull/5817)已通过全部 CI，查看https://example.org/docs的详情 [https://example.net/a(b)]说明",
        hrefs: [
          "https://github.com/AFK-surf/Cue/pull/5817",
          "https://example.org/docs",
          "https://example.net/a(b)",
        ],
      },
      {
        name: "leaves unencoded CJK suffix out of bare URLs while linking only the ASCII prefix",
        text: "https://example.com/中文?q=1",
        hrefs: ["https://example.com/"],
      },
      {
        name: "strips complete trailing HTML entities before trailing punctuation",
        text: "https://x.test/a&gt; https://x.test/b&gt;. (https://x.test/c&quot;), https://x.test/d?x=1&y=2;",
        hrefs: [
          "https://x.test/a",
          "https://x.test/b",
          "https://x.test/c",
          "https://x.test/d?x=1&y=2",
        ],
      },
      {
        name: "recognizes adjacent URLs separated by Chinese punctuation",
        text: "https://example.com/a，https://example.org/b。",
        hrefs: ["https://example.com/a", "https://example.org/b"],
      },
      {
        name: "keeps Markdown literal, with no nested anchors",
        text: "[Docs](https://example.com/docs) and https://example.org/",
        hrefs: ["https://example.com/docs", "https://example.org/"],
      },
      {
        name: "does not turn code spans into links",
        text: "`https://code.example` ``https://two.example ` inside`` https://example.com",
        hrefs: ["https://example.com"],
      },
      {
        name: "does not link indented code or multiline code spans",
        text: "    https://code.example\r\n\r\n`code\nhttps://span.example`\nhttps://example.com",
        hrefs: ["https://example.com"],
      },
      {
        name: "accepts explicit HTTP(S) only",
        text: "javascript:alert(1) data:text/html,hello file:///tmp/a ftp://example.com mailto:a@example.com www.example.com comma:task/cnv1_test",
        hrefs: [],
      },
      {
        name: "keeps encoded punctuation and avoids linking an invalid hostname",
        text: "https://example.com/a%EF%BC%8Cb https://",
        hrefs: ["https://example.com/a%EF%BC%8Cb"],
      },
    ].map((row) => [row.name, row] as [string, typeof row])
  )("%s", (_name, { text, hrefs }) => {
    check(text, hrefs);
  });

  it.each(["```", "~~~"])(
    "does not link fenced code (%s), even when unclosed",
    (fence) => {
      check(`https://example.com\n\n${fence}txt\nhttps://code.example\n`, [
        "https://example.com",
      ]);
    }
  );

  it.each(["\n", "\r\n", "\r"])(
    "preserves code boundaries with %j line endings",
    (newline) => {
      check(
        [
          "https://before.example",
          "",
          "~~~txt",
          "https://fenced.example",
          "~~~",
          "",
          "    https://indented.example",
          "",
          "https://after.example",
        ].join(newline),
        ["https://before.example", "https://after.example"]
      );
    }
  );

  it("does not interpret HTML or event handler text", () => {
    const container = check(
      '<img src=x onerror="alert(1)"> https://example.com/?q=%22%3E%3Cscript%3E',
      ["https://example.com/?q=%22%3E%3Cscript%3E"]
    );
    expect(container.querySelector("img, script")).toBeNull();
  });

  it("keeps ordinary text on the fast path", () => {
    expect(plainTextWithLinks("hello world")).toBeUndefined();
  });

  it.each([
    {
      name: "entity followed by period",
      text: "https://x.test/a&gt;.",
      hrefs: ["https://x.test/a"],
      segments: ["https://x.test/a", "&gt;."],
    },
    {
      name: "unencoded CJK suffix after ASCII path",
      text: "https://example.com/中文?q=1",
      hrefs: ["https://example.com/"],
      segments: ["https://example.com/", "中文?q=1"],
    },
    {
      name: "long trailing unbalanced closing parentheses",
      text: `https://x.test/${")".repeat(20_000)}`,
      hrefs: ["https://x.test/"],
      segments: ["https://x.test/", ")".repeat(20_000)],
    },
  ])(
    "preserves exact link text and remaining text for $name",
    ({ text, hrefs, segments }) => {
      const container = check(text, hrefs);
      expect(childTexts(container)).toEqual(segments);
    }
  );

  it("uses keyboard-focusable anchors with the existing new-tab fallback", async () => {
    check("https://example.com", ["https://example.com"]);
    const user = userEvent.setup();
    await user.tab();
    const anchor = screen.getByRole("link");
    expect(anchor).toHaveFocus();
    expect(anchor).toHaveAttribute("target", "_blank");
    expect(anchor).toHaveAttribute("rel", "noopener noreferrer");
  });
});
