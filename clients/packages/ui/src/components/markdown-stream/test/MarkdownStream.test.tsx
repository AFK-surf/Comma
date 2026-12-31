import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { afterEach, describe, expect, it, onTestFinished, vi } from "vitest";

vi.mock("mermaid", () => {
  const mermaid = {
    initialize: vi.fn(),
    render: vi.fn(async () => ({
      svg: [
        '<svg data-testid="mock-mermaid-svg" viewBox="0 0 120 40">',
        "<script>bad()</script>",
        '<g onload="bad()"><text>Mock Mermaid</text></g>',
        "</svg>",
      ].join(""),
    })),
  };

  return {
    default: mermaid,
    mermaid,
    mermaidAPI: mermaid,
  };
});

vi.mock("../shikiHighlightWorkerClient", () => ({
  renderCodeHighlightInWorker: vi.fn(
    async (code: string, _language: string, theme: string) => {
      let offset = 0;
      return {
        tokens: code.split(/\r\n|\r|\n/).map((content) => {
          const token = { content, offset, color: "#4d9375" };
          offset += content.length + 1;
          return [token];
        }),
        fg: "#393a34",
        bg: "#ffffff",
        themeName: theme,
      };
    }
  ),
}));

import { act, fireEvent, render, screen, waitFor } from "@comma/test-utils/render";
import { toast } from "../../toast";
import { ChevronDownSmallIcon, ChevronTopSmallIcon } from "../../icons";
import {
  createMarkdownStreamDocumentNodes,
  MarkdownStream,
  MarkdownStreamLinkDecoratorContext,
} from "../MarkdownStream";
import { stubProperty } from "@comma/test-utils/stub-property";

// Icons render in raw mode (paths only, no <mask id>), so glyph identity is
// asserted by comparing against a reference render of the icon component.
function iconSvgMarkup(icon: React.ReactElement) {
  const { container, unmount } = render(icon);
  const markup = container.querySelector("svg")?.innerHTML;
  unmount();
  return markup;
}

function comparableMarkdownHtml(container: HTMLElement) {
  return (
    container
      .querySelector(".markdown-stream")
      ?.innerHTML.replace(/ data-custom-id="[^"]*"/g, "") ?? ""
  );
}

// One external link under a wrapping decorator, streamed or final — the
// finality-gate test renders both states of the same stream.
const decoratedLinkStream = (final: boolean) => (
  <MarkdownStreamLinkDecoratorContext.Provider
    value={({ anchor, href }) => (
      <span data-decorated-href={href} data-testid={`decorated:${href}`}>
        {anchor}
      </span>
    )}
  >
    <MarkdownStream
      content="See [docs](https://comma.ai/docs)."
      final={final}
      streamId="markdown-stream-streaming-link-test"
    />
  </MarkdownStreamLinkDecoratorContext.Provider>
);

/**
 * Runs the timers due in `ms` at once, then lets React commit. No real time
 * passes: the work costs only its CPU, not a trip through the event loop per
 * timer.
 */
const advanceTimersByTime = async (ms: number) => {
  act(() => {
    vi.advanceTimersByTime(ms);
  });
  await act(async () => {});
};

const flushMicrotasks = async () => {
  await act(async () => {
    await Promise.resolve();
    await Promise.resolve();
  });
};

describe("MarkdownStream", () => {
  it("uses the same footnote grammar when handing content to compiled nodes", () => {
    const content = "[^detail]\n\n[^detail]: A footnote.";
    const { container, rerender } = render(
      <MarkdownStream content={content} streamId="compiled-footnote" />
    );
    expect(container.querySelector(".math-block")).toBeNull();
    rerender(
      <MarkdownStream
        final
        nodes={createMarkdownStreamDocumentNodes([{ type: "markdown", text: content }])}
        streamId="compiled-footnote"
      />
    );
    expect(container.querySelector(".math-block")).toBeNull();
    expect(container.querySelector("a[href^='#footnote-']")).not.toBeNull();
    expect(container).toHaveTextContent("A footnote.");
  });

  it("keeps linked image previews inside one navigable link", () => {
    const { container, rerender } = render(
      <MarkdownStream
        content="[![Diagram](/diagram.png)](https://comma.ai/docs)"
        streamId="linked-image"
      />
    );
    const image = screen.getByAltText("Diagram");
    const anchor = image.closest("a");
    expect(anchor).toHaveAttribute("href", "https://comma.ai/docs");
    expect(container.querySelectorAll("a")).toHaveLength(1);
    expect(container.querySelector("a a")).toBeNull();

    rerender(
      <MarkdownStream
        content="[![Diagram](/diagram.png)](https://comma.ai/docs)\n\nMore text."
        final
        streamId="linked-image"
      />
    );
    expect(screen.getByAltText("Diagram")).toBe(image);
    expect(image.closest("a")).toBe(anchor);
    expect(container.querySelectorAll("a")).toHaveLength(1);
  });

  it("never loads an image whose address is still streaming", () => {
    const streaming = "A streaming image URL follows.\n\n![Local preview](http://1";
    const complete =
      "A streaming image URL follows.\n\n![Local preview](https://images.example/preview.svg)";
    const props = { smoothStreaming: false as const, streamId: "streaming-image-url" };
    const { container, rerender } = render(
      <MarkdownStream {...props} content={streaming} final={false} />
    );
    const preview = container.querySelector(".markdown-stream-image-preview");
    expect(preview).toHaveAttribute("aria-busy", "true");
    expect(preview).not.toHaveAttribute("href");
    expect(container.querySelector("img")).toBeNull();

    rerender(<MarkdownStream {...props} content={complete} final={false} />);
    expect(screen.getByRole("img", { name: "Local preview" })).toHaveAttribute(
      "src",
      "https://images.example/preview.svg"
    );

    // A reply that ends before the address does shows what was written, and loads nothing.
    rerender(<MarkdownStream {...props} content={streaming} final />);
    expect(container.querySelector("img")).toBeNull();
    expect(container).toHaveTextContent("![Local preview](http://1");
  });

  afterEach(() => {
    vi.restoreAllMocks();
    toast.dismissAll();
    vi.unstubAllGlobals();
  });

  it("renders markdown with Comma-owned text, links, table, and code block header", () => {
    render(
      <MarkdownStream
        content={[
          "# Release notes",
          "",
          "Use **Comma** with [docs](https://comma.ai).",
          "",
          "| Feature | Status |",
          "| --- | --- |",
          "| Streaming | Ready |",
          "",
          "```tsx",
          "const ready = true",
          "```",
        ].join("\n")}
        final
        streamId="markdown-stream-test"
      />
    );

    expect(screen.getByRole("heading", { name: "Release notes" })).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "docs" })).toHaveAttribute(
      "href",
      "https://comma.ai"
    );
    expect(screen.getByText("Streaming")).toBeInTheDocument();
    expect(screen.getByText("Ready")).toBeInTheDocument();
    expect(screen.getByText("tsx")).toBeInTheDocument();
    expect(screen.getByText("const ready = true")).toBeInTheDocument();
  });

  it("renders plain anchors when no link decorator is provided", () => {
    const { container } = render(
      <MarkdownStream
        content="See [docs](https://comma.ai/docs), [Inbox](/inbox) and [top](#top)."
        final
        streamId="markdown-stream-undecorated-link-test"
      />
    );

    const docs = screen.getByRole("link", { name: "docs" });
    expect(docs).toHaveAttribute("href", "https://comma.ai/docs");
    expect(docs).toHaveAttribute("target", "_blank");
    expect(screen.getByRole("link", { name: "Inbox" })).toHaveAttribute(
      "href",
      "/inbox"
    );
    expect(screen.getByRole("link", { name: "top" })).toHaveAttribute("href", "#top");
    expect(container.querySelector("[data-testid^='decorated:']")).toBeNull();
  });

  it("routes only external anchors through the link decorator", () => {
    render(
      <MarkdownStreamLinkDecoratorContext.Provider
        value={({ anchor, href }) => (
          <span data-decorated-href={href} data-testid={`decorated:${href}`}>
            {anchor}
          </span>
        )}
      >
        <MarkdownStream
          content="See [docs](https://comma.ai/docs), [Inbox](/inbox) and [top](#top)."
          final
          streamId="markdown-stream-decorated-link-test"
        />
      </MarkdownStreamLinkDecoratorContext.Provider>
    );

    // The decorator receives the exact anchor MarkdownStream renders today.
    const wrapper = screen.getByTestId("decorated:https://comma.ai/docs");
    const docs = screen.getByRole("link", { name: "docs" });
    expect(wrapper).toContainElement(docs);
    expect(docs).toHaveAttribute("href", "https://comma.ai/docs");
    expect(docs).toHaveAttribute("target", "_blank");
    expect(docs).toHaveAttribute("rel", "noopener noreferrer");

    // Internal and same-document anchors stay bare.
    const inbox = screen.getByRole("link", { name: "Inbox" });
    expect(inbox).toHaveAttribute("href", "/inbox");
    expect(inbox.closest("[data-decorated-href]")).toBeNull();
    const top = screen.getByRole("link", { name: "top" });
    expect(top).toHaveAttribute("href", "#top");
    expect(top.closest("[data-decorated-href]")).toBeNull();
  });

  it("keeps anchors bare until the stream is final so decorators never see a partial href", () => {
    const { container, rerender } = render(decoratedLinkStream(false));

    // While streaming the anchor renders bare: the decorator must never
    // observe a possibly-truncated href, and the anchor keeps one identity.
    const streamingAnchor = container.querySelector('a[href="https://comma.ai/docs"]');
    expect(streamingAnchor).not.toBeNull();
    expect(streamingAnchor?.closest("[data-decorated-href]")).toBeNull();
    expect(container.querySelector("[data-decorated-href]")).toBeNull();

    rerender(decoratedLinkStream(true));

    const finalAnchor = screen.getByRole("link", { name: "docs" });
    expect(finalAnchor).toHaveAttribute("href", "https://comma.ai/docs");
    expect(screen.getByTestId("decorated:https://comma.ai/docs")).toContainElement(
      finalAnchor
    );
  });

  it("resolves trusted inline element keys without exposing application data in Markdown", () => {
    const { container } = render(
      <MarkdownStream
        final
        nodes={createMarkdownStreamDocumentNodes([
          { type: "markdown", text: "Before " },
          { type: "inline", key: "element-1" },
          { type: "markdown", text: " after." },
        ])}
        inlineElements={
          new Map([
            [
              "element-1",
              <a href="/tasks/public-task" key="task">
                Deploy report
              </a>,
            ],
          ])
        }
        streamId="markdown-stream-inline-element-test"
      />
    );

    expect(screen.getByRole("link", { name: "Deploy report" })).toHaveAttribute(
      "href",
      "/tasks/public-task"
    );
    expect(container).toHaveTextContent("Before Deploy report after.");
    expect(container.innerHTML).not.toContain("element-1</");
  });

  it("keeps an unregistered comma-inline tag inert as literal text", () => {
    const { container } = render(
      <MarkdownStream
        content={'Untrusted <comma-inline data-key="element-1"></comma-inline> text.'}
        final
        streamId="markdown-stream-untrusted-inline-element-test"
      />
    );

    expect(container).toHaveTextContent(
      'Untrusted <comma-inline data-key="element-1"></comma-inline> text.'
    );
    expect(container.querySelector("comma-inline")).toBeNull();
  });

  it("does not register custom components while React is rendering", () => {
    const consoleError = vi.spyOn(console, "error").mockImplementation(() => {});

    try {
      const { rerender } = render(
        <MarkdownStream
          content="First stream subscribes to renderer state."
          final
          streamId="markdown-stream-render-registration-test-a"
        />
      );
      rerender(
        <>
          <MarkdownStream
            content="First stream remains mounted."
            final
            streamId="markdown-stream-render-registration-test-a"
          />
          <MarkdownStream
            content="Second stream should not update the first stream during render."
            final
            streamId="markdown-stream-render-registration-test-b"
          />
        </>
      );

      const messages = consoleError.mock.calls
        .map((call) => call.map(String).join(" "))
        .join("\n");
      expect(messages).not.toContain(
        "Cannot update a component (`%s`) while rendering a different component"
      );
    } finally {
      consoleError.mockRestore();
    }
  });

  it("copies code blocks through the custom header action", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    const onCopyCode = vi.fn();
    stubProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });

    render(
      <MarkdownStream
        content={"```ts\nconst copied = true\n```"}
        final
        onCopyCode={onCopyCode}
        streamId="markdown-stream-copy-test"
      />
    );

    const copyButton = screen.getByRole("button", { name: "Copy code" });
    expect(copyButton).toHaveTextContent("");
    expect(copyButton.querySelector("svg")).toBeTruthy();
    expect(copyButton.querySelector(".t-icon-swap")).toHaveAttribute("data-state", "a");
    expect(copyButton.querySelector(".t-icon-swap")).toHaveAttribute(
      "data-swap-blur",
      "none"
    );
    expect(copyButton.querySelectorAll(".t-icon")).toHaveLength(2);

    fireEvent.click(copyButton);

    await waitFor(() => {
      expect(writeText).toHaveBeenCalledWith("const copied = true");
    });
    expect(onCopyCode).toHaveBeenCalledWith({
      code: "const copied = true",
      language: "ts",
      loading: false,
    });
    // The copied state commits after the awaited clipboard write resolves, a
    // microtask past the call the waitFor above observed.
    const copiedButton = await screen.findByRole("button", { name: "Code copied" });
    expect(copiedButton).toHaveTextContent("");
    expect(copiedButton.querySelector("svg")).toBeTruthy();
    expect(copiedButton.querySelector(".t-icon-swap")).toHaveAttribute(
      "data-state",
      "b"
    );
  });

  it("copies code through the runtime-owned clipboard adapter", async () => {
    const success = vi.spyOn(toast, "success");
    const writeText = vi.fn().mockResolvedValue(undefined);

    render(
      <MarkdownStream
        clipboard={{ writeText }}
        content={"```ts\nconst copiedInElectron = true\n```"}
        final
        streamId="markdown-stream-runtime-clipboard-test"
      />
    );

    fireEvent.click(screen.getByRole("button", { name: "Copy code" }));

    await waitFor(() => {
      expect(writeText).toHaveBeenCalledWith("const copiedInElectron = true");
    });
    expect(
      await screen.findByRole("button", { name: "Code copied" })
    ).toBeInTheDocument();
    expect(success).toHaveBeenCalledWith(
      "Copied",
      expect.objectContaining({ id: "copy-feedback" })
    );
  });

  it("reports a rejected code copy without confirming or notifying the caller of success", async () => {
    const success = vi.spyOn(toast, "success");
    const error = vi.spyOn(toast, "error");
    const onCopyCode = vi.fn();
    render(
      <MarkdownStream
        clipboard={{
          writeText: async () => {
            throw new Error("denied");
          },
        }}
        content={"```ts\nconst value = true\n```"}
        final
        onCopyCode={onCopyCode}
        streamId="failed-copy"
      />
    );
    fireEvent.click(screen.getByRole("button", { name: "Copy code" }));
    await waitFor(() =>
      expect(error).toHaveBeenCalledWith(
        "Couldn’t copy",
        expect.objectContaining({ id: "copy-feedback" })
      )
    );
    expect(success).not.toHaveBeenCalled();
    expect(onCopyCode).not.toHaveBeenCalled();
    expect(screen.getByRole("button", { name: "Copy code" })).toBeInTheDocument();
  });

  it("activates syntax highlighting only when a code block nears the viewport", async () => {
    let intersectionCallback: IntersectionObserverCallback | undefined;
    let intersectionOptions: IntersectionObserverInit | undefined;
    const observed = new Set<Element>();

    class TestIntersectionObserver implements IntersectionObserver {
      readonly root = null;
      readonly rootMargin = "0px";
      readonly scrollMargin = "0px";
      readonly thresholds = [0];

      constructor(
        callback: IntersectionObserverCallback,
        options?: IntersectionObserverInit
      ) {
        intersectionCallback = callback;
        intersectionOptions = options;
      }

      disconnect() {
        observed.clear();
      }

      observe(target: Element) {
        observed.add(target);
      }

      takeRecords() {
        return [];
      }

      unobserve(target: Element) {
        observed.delete(target);
      }
    }

    vi.stubGlobal("IntersectionObserver", TestIntersectionObserver);
    const highlighter = await import("../shikiHighlightWorkerClient");
    const createRenderer = vi.mocked(highlighter.renderCodeHighlightInWorker);
    createRenderer.mockClear();

    const { container } = render(
      <MarkdownStream
        content={"```ts\nconst nearViewport = true\n```"}
        final
        streamId="markdown-stream-lazy-highlight-test"
      />
    );

    expect(intersectionOptions).toMatchObject({ root: null, rootMargin: "480px 0px" });
    expect(observed.size).toBe(1);
    expect(createRenderer).not.toHaveBeenCalled();
    expect(container.querySelector(".shiki-fallback")).toHaveTextContent(
      "const nearViewport = true"
    );

    const target = Array.from(observed)[0];
    await act(async () => {
      intersectionCallback?.(
        [
          {
            intersectionRatio: 1,
            isIntersecting: true,
            target,
          } as IntersectionObserverEntry,
        ],
        {} as IntersectionObserver
      );
    });

    await waitFor(() => {
      expect(createRenderer).toHaveBeenCalledOnce();
      expect(
        container.querySelector(
          ".code-block-render:not(.code-block-render-pending) code"
        )
      ).toHaveTextContent("const nearViewport = true");
    });
  });

  it("collapses code taller than 480px and toggles all lines", async () => {
    const scrollHeight = vi
      .spyOn(HTMLElement.prototype, "scrollHeight", "get")
      .mockImplementation(function (this: HTMLElement) {
        return this.classList.contains("code-block-content") ? 640 : 266;
      });
    const code = Array.from(
      { length: 37 },
      (_, index) => `const line${index} = ${index}`
    ).join("\n");

    try {
      const { container } = render(
        <MarkdownStream
          content={`\`\`\`ts\n${code}\n\`\`\``}
          final
          streamId="markdown-stream-expand-code-test"
        />
      );

      const codeBody = container.querySelector(".markdown-stream-code-body");
      expect(container.querySelector(".markdown-stream-code-fade")).toBeTruthy();
      expect(codeBody).not.toHaveTextContent("const line36 = 36");

      const expandButton = screen.getByRole("button", { name: "Expand (37 lines)" });
      expect(expandButton).toHaveAttribute("aria-expanded", "false");
      expect(expandButton.querySelector("svg")?.innerHTML).toBe(
        iconSvgMarkup(<ChevronDownSmallIcon />)
      );
      fireEvent.click(expandButton);

      expect(codeBody).toHaveTextContent("const line36 = 36");
      expect(container.querySelector(".markdown-stream-code-fade")).toBeNull();
      const collapseButton = screen.getByRole("button", { name: "Collapse" });
      expect(collapseButton).toBe(expandButton);
      expect(collapseButton).toHaveAttribute("aria-expanded", "true");
      expect(collapseButton.querySelector("svg")?.innerHTML).toBe(
        iconSvgMarkup(<ChevronTopSmallIcon />)
      );

      fireEvent.click(collapseButton);
      expect(screen.getByRole("button", { name: "Expand (37 lines)" })).toHaveAttribute(
        "aria-expanded",
        "false"
      );
      expect(codeBody).not.toHaveTextContent("const line36 = 36");
    } finally {
      scrollHeight.mockRestore();
    }
  });

  it("does not offer expansion when code is at most 480px tall", () => {
    const scrollHeight = vi
      .spyOn(HTMLElement.prototype, "scrollHeight", "get")
      .mockReturnValue(480);

    try {
      const { container } = render(
        <MarkdownStream
          content={"```ts\nconst compact = true\n```"}
          final
          streamId="markdown-stream-compact-code-test"
        />
      );

      expect(container.querySelector(".markdown-stream-code-fade")).toBeNull();
      expect(screen.queryByRole("button", { name: /Expand/ })).toBeNull();
    } finally {
      scrollHeight.mockRestore();
    }
  });

  it("remeasures collapsibility after an asynchronous Shiki streaming update", async () => {
    const scrollHeight = vi
      .spyOn(HTMLElement.prototype, "scrollHeight", "get")
      .mockImplementation(function (this: HTMLElement) {
        const renderedCode = this.querySelector<HTMLElement>(
          ".code-block-render:not(.code-block-render-pending) code"
        )?.textContent;
        if (
          this.matches(".markdown-stream-code-body, .code-block-content") &&
          renderedCode
        ) {
          return renderedCode.split(/\r\n|\r|\n/).length > 20 ? 640 : 320;
        }
        return 266;
      });
    const shortCode = Array.from(
      { length: 8 },
      (_, index) => `const initialLine${index} = ${index}`
    ).join("\n");
    const longCode = Array.from(
      { length: 37 },
      (_, index) => `const streamedLine${index} = ${index}`
    ).join("\n");

    try {
      const { container, rerender } = render(
        <MarkdownStream
          content={`\`\`\`ts\n${shortCode}`}
          final={false}
          streamId="markdown-stream-async-height-test"
        />
      );

      await waitFor(() => {
        expect(
          container.querySelector(
            ".code-block-render:not(.code-block-render-pending) code"
          )
        ).toHaveTextContent("const initialLine7 = 7");
      });
      expect(screen.queryByRole("button", { name: /Expand/ })).toBeNull();

      rerender(
        <MarkdownStream
          content={`\`\`\`ts\n${longCode}`}
          final={false}
          streamId="markdown-stream-async-height-test"
        />
      );

      await waitFor(() => {
        expect(
          container.querySelector(
            ".code-block-render:not(.code-block-render-pending) code"
          )
        ).toHaveTextContent("const streamedLine31 = 31");
      });
      expect(
        container.querySelector(
          ".code-block-render:not(.code-block-render-pending) code"
        )
      ).not.toHaveTextContent("const streamedLine36 = 36");
      await waitFor(() => {
        expect(
          screen.getByRole("button", { name: "Expand (37 lines)" })
        ).toHaveAttribute("aria-expanded", "false");
      });
      fireEvent.click(screen.getByRole("button", { name: "Expand (37 lines)" }));
      await waitFor(() => {
        expect(
          container.querySelector(
            ".code-block-render:not(.code-block-render-pending) code"
          )
        ).toHaveTextContent("const streamedLine36 = 36");
      });
    } finally {
      scrollHeight.mockRestore();
    }
  });

  it("translates a Mermaid failure without restarting either diagram", async () => {
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    const mermaid = vi.mocked((await import("mermaid")).default.render);
    mermaid.mockClear();
    const diagram = (
      <MarkdownStream
        content={["```mermaid", "flowchart TD", " A --> B", "```"].join("\n")}
        final
        streamId="stable-diagram"
      />
    );
    const view = render(<CommaI18nProvider locale="en">{diagram}</CommaI18nProvider>);
    await screen.findByTestId("mock-mermaid-svg");
    expect(mermaid).toHaveBeenCalledOnce();
    view.rerender(<CommaI18nProvider locale="zh-CN">{diagram}</CommaI18nProvider>);
    expect(view.container.querySelector('[aria-busy="true"]')).toBeNull();
    expect(mermaid).toHaveBeenCalledOnce();
    view.unmount();
    mermaid.mockResolvedValueOnce({ svg: "", diagramType: "flowchart" });
    const failed = render(<CommaI18nProvider locale="en">{diagram}</CommaI18nProvider>);
    await screen.findByText("Mermaid produced an empty SVG.");
    failed.rerender(<CommaI18nProvider locale="zh-CN">{diagram}</CommaI18nProvider>);
    expect(screen.getByText("Mermaid 生成了空的 SVG。")).toBeVisible();
    expect(mermaid).toHaveBeenCalledTimes(2);
  });

  it("switches Mermaid modes and exposes icon-only copy feedback", async () => {
    const success = vi.spyOn(toast, "success");
    const writeText = vi.fn().mockResolvedValue(undefined);
    stubProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });

    const { container } = render(
      <MarkdownStream
        content={["```mermaid", "flowchart TD", "  A --> B", "```"].join("\n")}
        final
        streamId="markdown-stream-mermaid-controls-test"
      />
    );

    const previewButton = screen.getByRole("button", { name: "Preview" });
    const sourceButton = screen.getByRole("button", { name: "Source" });
    expect(previewButton).toHaveAttribute("aria-pressed", "true");
    expect(sourceButton).toHaveAttribute("aria-pressed", "false");
    expect(container.querySelector(".markdown-stream-mermaid-toolbar")).toBeTruthy();

    fireEvent.click(sourceButton);

    expect(previewButton).toHaveAttribute("aria-pressed", "false");
    expect(sourceButton).toHaveAttribute("aria-pressed", "true");
    expect(container.querySelector(".markdown-stream-code-source")).toHaveTextContent(
      "flowchart TD"
    );

    const copyButton = screen.getByRole("button", { name: "Copy Mermaid code" });
    expect(copyButton).toHaveTextContent("");
    expect(copyButton.querySelector("svg")).toBeTruthy();
    fireEvent.click(copyButton);

    await waitFor(() => {
      expect(writeText).toHaveBeenCalledWith("flowchart TD\n  A --> B");
    });
    // The label changes once the clipboard write has resolved.
    expect(
      await screen.findByRole("button", { name: "Mermaid code copied" })
    ).toBeInTheDocument();
    expect(success).toHaveBeenCalledWith(
      "Copied",
      expect.objectContaining({ id: "copy-feedback" })
    );
  });

  it("renders highlighted code tokens, Mermaid SVG, and KaTeX math while streaming", async () => {
    const { container } = render(
      <MarkdownStream
        content={[
          "```tsx",
          "const highlighted = true",
          "```",
          "",
          "```mermaid",
          "flowchart TD",
          "  A --> B",
          "```",
          "",
          "Inline math $E = mc^2$.",
          "",
          "$$",
          "a^2 + b^2 = c^2",
          "$$",
        ].join("\n")}
        final={false}
        streamId="markdown-stream-enhanced-renderer-test"
      />
    );

    await waitFor(() => {
      expect(
        container.querySelector(".shiki:not(.shiki-fallback) .line span")
      ).toBeTruthy();
    });
    await waitFor(() => {
      expect(
        container.querySelector(
          ".markdown-stream-mermaid-svg svg[data-testid='mock-mermaid-svg']"
        )
      ).toBeTruthy();
    });
    expect(container.querySelector(".markdown-stream-mermaid-svg")).toHaveTextContent(
      "Mock Mermaid"
    );
    expect(container.querySelector(".markdown-stream-mermaid-svg script")).toBeNull();
    expect(container.querySelector("[onload]")).toBeNull();
    await waitFor(() => {
      expect(container.querySelector(".katex")).toBeTruthy();
    });
  });

  it("syntax-highlights a code block while its fence is still streaming", async () => {
    const highlighter = await import("../shikiHighlightWorkerClient");
    const createShikiStreamCachedRenderer = vi.mocked(
      highlighter.renderCodeHighlightInWorker
    );
    createShikiStreamCachedRenderer.mockClear();

    const pendingCode = ["```tsx", "const pending = true"].join("\n");
    const { container, rerender } = render(
      <MarkdownStream
        content={pendingCode}
        final={false}
        streamId="markdown-stream-loading-code-highlight-test"
      />
    );

    await waitFor(() => {
      expect(createShikiStreamCachedRenderer).toHaveBeenCalled();
      expect(
        container.querySelector(
          ".code-block-render:not(.code-block-render-pending) code"
        )
      ).toHaveTextContent("const pending = true");
    });
    expect(createShikiStreamCachedRenderer).toHaveBeenCalledWith(
      "const pending = true",
      "tsx",
      "vitesse-light"
    );

    rerender(
      <MarkdownStream
        content={`${pendingCode}\n\`\`\``}
        final={false}
        streamId="markdown-stream-loading-code-highlight-test"
      />
    );

    await waitFor(() => {
      expect(
        container.querySelector(
          ".code-block-render:not(.code-block-render-pending) code"
        )
      ).toHaveTextContent("const pending = true");
    });
  });

  it("defers Mermaid preview rendering until a streaming fence is complete", async () => {
    const mermaidModule = await import("mermaid");
    const mermaidRender = vi.mocked(mermaidModule.default.render);
    mermaidRender.mockClear();

    const pendingCode = ["```mermaid", "flowchart TD", "  A --> B"].join("\n");
    const { container, rerender } = render(
      <MarkdownStream
        content={pendingCode}
        final={false}
        streamId="markdown-stream-loading-mermaid-preview-test"
      />
    );

    await advanceTimersByTime(240);
    await flushMicrotasks();

    expect(mermaidRender).not.toHaveBeenCalled();
    expect(
      container.querySelector(
        ".markdown-stream-mermaid-svg svg[data-testid='mock-mermaid-svg']"
      )
    ).toBeNull();

    rerender(
      <MarkdownStream
        content={`${pendingCode}\n\`\`\``}
        final={false}
        streamId="markdown-stream-loading-mermaid-preview-test"
      />
    );

    await advanceTimersByTime(0);
    await flushMicrotasks();

    expect(mermaidRender).toHaveBeenCalled();
    expect(
      container.querySelector(
        ".markdown-stream-mermaid-svg svg[data-testid='mock-mermaid-svg']"
      )
    ).toBeTruthy();
  });

  it("defers footnote footer until the stream is final", () => {
    const content = [
      "Footnote reference appears while streaming.[^stream]",
      "",
      "[^stream]: Footer content should not move during generation.",
    ].join("\n");
    const { rerender } = render(
      <MarkdownStream
        content={content}
        final={false}
        streamId="markdown-stream-footnote-streaming-test"
      />
    );

    expect(screen.getByRole("link", { name: "[stream]" })).toBeInTheDocument();
    expect(
      screen.queryByText("Footer content should not move during generation.")
    ).not.toBeInTheDocument();

    rerender(
      <MarkdownStream
        content={content}
        final
        streamId="markdown-stream-footnote-streaming-test"
      />
    );

    expect(
      screen.getByText("Footer content should not move during generation.")
    ).toBeInTheDocument();
  });

  it("shows each current prefix clearly by default without character playback", () => {
    const { container, rerender } = render(
      <MarkdownStream content="Ready 👋" streamId="clear-default" />
    );
    const text = container.querySelector("p span");
    expect(container).toHaveTextContent("Ready 👋");
    expect(container.querySelector(".markdown-stream-char-enter")).toBeNull();
    rerender(
      <MarkdownStream
        content="Ready 👋 — **new** words arrive"
        streamId="clear-default"
      />
    );
    expect(container).toHaveTextContent("Ready 👋 — new words arrive");
    expect(container.querySelector("p span")).toBe(text);
    expect(container.querySelector(".markdown-stream-char-slot")).toBeNull();
  });

  it("keeps root renderer and DOM identity when live blocks become stable or final", async () => {
    const codeBlock = ["```tsx", "const promoted = true", "```"].join("\n");
    const tail = "The final live paragraph keeps its renderer.";
    const { container, rerender } = render(
      <MarkdownStream
        content={codeBlock}
        final={false}
        smoothStreaming={false}
        streamId="markdown-stream-root-promotion-identity-test"
      />
    );

    await waitFor(() => {
      expect(
        container.querySelector(".markdown-stream-code-block .shiki")
      ).toBeTruthy();
    });

    const liveCodeBlock = container.querySelector(".markdown-stream-code-block");
    const liveCodeRenderer = liveCodeBlock?.closest(".markdown-renderer");
    expect(liveCodeBlock).toBeTruthy();
    expect(liveCodeRenderer).toBeTruthy();

    rerender(
      <MarkdownStream
        content={`${codeBlock}\n\n${tail}`}
        final={false}
        smoothStreaming={false}
        streamId="markdown-stream-root-promotion-identity-test"
      />
    );

    const stableCodeBlock = container.querySelector(".markdown-stream-code-block");
    expect(stableCodeBlock).toBe(liveCodeBlock);
    expect(stableCodeBlock?.closest(".markdown-renderer")).toBe(liveCodeRenderer);

    const liveTail = await waitFor(() => {
      const paragraph = Array.from(container.querySelectorAll("p")).find(
        (candidate) => candidate.textContent === tail
      );
      expect(paragraph).toBeTruthy();
      return paragraph;
    });
    const liveTailRenderer = liveTail?.closest(".markdown-renderer");
    expect(liveTailRenderer).toBeTruthy();

    rerender(
      <MarkdownStream
        content={`${codeBlock}\n\n${tail}`}
        final
        smoothStreaming={false}
        streamId="markdown-stream-root-promotion-identity-test"
      />
    );

    const finalTail = Array.from(container.querySelectorAll("p")).find(
      (candidate) => candidate.textContent === tail
    );
    expect(finalTail).toBe(liveTail);
    expect(finalTail?.closest(".markdown-renderer")).toBe(liveTailRenderer);
  });

  it("does not exceed update depth when complete blur content is scrubbed backward", async () => {
    const content = [
      "# Streaming scrub",
      "",
      "This paragraph is long enough to build a complete blur queue before the story progress slider jumps backward.",
      "",
      "```mermaid",
      "flowchart TD",
      "  A --> B",
      "```",
      "",
      "Tail text that should disappear when the progress slider moves backward.",
    ].join("\n");
    const { rerender, container } = render(
      <MarkdownStream
        blurAnimation={{
          characterDelayMs: 2,
          durationMs: 40,
        }}
        content={content.slice(0, 160)}
        ensureBlurAnimation
        final={false}
        smoothStreaming={false}
        streamId="markdown-stream-complete-blur-scrub-backward-test"
      />
    );

    await advanceTimersByTime(16);

    rerender(
      <MarkdownStream
        blurAnimation={{
          characterDelayMs: 2,
          durationMs: 40,
        }}
        content={content.slice(0, 28)}
        ensureBlurAnimation
        final={false}
        smoothStreaming={false}
        streamId="markdown-stream-complete-blur-scrub-backward-test"
      />
    );

    await advanceTimersByTime(0);

    rerender(
      <MarkdownStream
        blurAnimation={{
          characterDelayMs: 2,
          durationMs: 40,
        }}
        content={content.slice(0, 96)}
        ensureBlurAnimation
        final={false}
        smoothStreaming={false}
        streamId="markdown-stream-complete-blur-scrub-backward-test"
      />
    );

    await advanceTimersByTime(16);

    expect(container.textContent).toContain("S");
  });

  it("atomically presents a same-stream non-prefix replacement without clearing readable text", async () => {
    const previousContent = [
      "# Stable answer A",
      "",
      "Alpha context stays readable during replacement. ".repeat(8),
      "",
      "RETARGET_A_READY",
    ].join("\n");
    const replacementContent = [
      "# Replacement answer B",
      "",
      "Beta context is unrelated to the previous prefix. ".repeat(8),
      "",
      "RETARGET_B_READY",
    ].join("\n");
    const props = {
      blurAnimation: {
        characterDelayMs: 1,
        durationMs: 20,
      },
      ensureBlurAnimation: true,
      final: false,
      smoothStreaming: false as const,
      streamId: "markdown-stream-complete-blur-non-prefix-retarget-test",
    };
    const { container, rerender } = render(
      <MarkdownStream {...props} content={previousContent} />
    );

    await advanceTimersByTime(2_000);
    expect(container.textContent).toContain("RETARGET_A_READY");
    expect((container.textContent ?? "").trim().length).toBeGreaterThan(300);
    const streamRoot = container.querySelector(".markdown-stream");

    rerender(<MarkdownStream {...props} content={replacementContent} />);

    expect(container.textContent).toContain("RETARGET_B_READY");
    expect(container.textContent).not.toContain("RETARGET_A_READY");
    expect((container.textContent ?? "").trim().length).toBeGreaterThan(300);
    expect(container.querySelector(".markdown-stream-char-enter")).toBeNull();
    expect(container.querySelector(".markdown-stream")).toBe(streamRoot);
    expect(container.querySelectorAll(".markdown-stream")).toHaveLength(1);
  });

  it("does not duplicate code fence prefixes while the fence content grows", async () => {
    const { rerender, container } = render(
      <MarkdownStream
        content={"```d2\ndirect"}
        final={false}
        smoothStreaming={false}
        streamId="markdown-stream-code-prefix-dedupe-test"
      />
    );

    rerender(
      <MarkdownStream
        content={"```d2\ndirection: right\nSSE -> Parser: chunk"}
        final={false}
        smoothStreaming={false}
        streamId="markdown-stream-code-prefix-dedupe-test"
      />
    );

    await waitFor(() => {
      expect(container.textContent).toContain("direction: right");
    });
    expect(container.textContent).not.toContain("directdirection");
  });

  it.each([
    {
      appended: ["# Stable", "", "- one", "- two"].join("\n"),
      initial: ["# Stable", "", "- one"].join("\n"),
      label: "list",
    },
    {
      appended: [
        "# Stable",
        "",
        "| A | B |",
        "| --- | --- |",
        "| 1 | 2 |",
        "| 3 | 4 |",
      ].join("\n"),
      initial: ["# Stable", "", "| A | B |", "| --- | --- |", "| 1 | 2 |"].join("\n"),
      label: "table",
    },
  ])(
    "matches a full-rendered $label DOM as it streams",
    ({ appended, initial, label }) => {
      const props = {
        animation: "none" as const,
        final: false,
        smoothStreaming: false as const,
        streamId: `markdown-stream-tail-${label}-test`,
      };
      const { container, rerender } = render(
        <MarkdownStream {...props} content={initial} />
      );

      rerender(<MarkdownStream {...props} content={appended} />);

      const { container: fullContainer } = render(
        <MarkdownStream
          {...props}
          content={appended}
          streamId={`markdown-stream-tail-${label}-full-reference`}
        />
      );
      expect(comparableMarkdownHtml(container)).toBe(
        comparableMarkdownHtml(fullContainer)
      );
    }
  );

  it("links a reference once its definition arrives after it", () => {
    const initial = ["[Guide][guide]", "", "Tail paragraph"].join("\n");
    const appended = `${initial}\n\n[guide]: https://example.com/guide`;
    const props = {
      animation: "none" as const,
      final: false,
      smoothStreaming: false as const,
      streamId: "markdown-stream-tail-reference-definition-test",
    };
    const { rerender } = render(<MarkdownStream {...props} content={initial} />);

    rerender(<MarkdownStream {...props} content={appended} />);

    expect(screen.getByRole("link", { name: "Guide" })).toHaveAttribute(
      "href",
      "https://example.com/guide"
    );
  });

  it("updates a reference definition without restarting an unchanged code block", async () => {
    const initial = "[Guide][guide]\n\n```ts\nconst ready = true\n```\n\nTail";
    const props = {
      animation: "none" as const,
      final: false,
      smoothStreaming: false as const,
      streamId: "markdown-stream-reference-code-continuity-test",
    };
    const { container, rerender } = render(
      <MarkdownStream {...props} content={initial} />
    );
    await waitFor(() => {
      expect(
        container.querySelector(
          ".code-block-render:not(.code-block-render-pending) code"
        )
      ).toHaveTextContent("const ready = true");
    });
    const highlighted = container.querySelector(".code-block-render:not(.hidden)");
    const appended = `${initial}\n\n[guide]: https://example.com/guide`;

    rerender(<MarkdownStream {...props} content={appended} />);

    expect(screen.getByRole("link", { name: "Guide" })).toHaveAttribute(
      "href",
      "https://example.com/guide"
    );
    expect(container.querySelector(".code-block-render:not(.hidden)")).toBe(
      highlighted
    );
    expect(container.querySelector(".code-fallback-plain")).toBeNull();
  });

  it("links a reference once a multiline definition arrives after it", () => {
    const initial = ["[Guide][guide name]", "", "Tail paragraph"].join("\n");
    const appended = `${initial}\n\n[guide\n name]: https://example.com/guide`;
    const props = {
      animation: "none" as const,
      final: false,
      smoothStreaming: false as const,
      streamId: "markdown-stream-tail-multiline-reference-definition-test",
    };
    const { rerender } = render(<MarkdownStream {...props} content={initial} />);

    rerender(<MarkdownStream {...props} content={appended} />);

    expect(screen.getByRole("link", { name: "Guide" })).toHaveAttribute(
      "href",
      "https://example.com/guide"
    );
  });

  it("links a footnote once its definition arrives after it", () => {
    const initial = ["Note[^detail]", "", "Tail paragraph"].join("\n");
    const appended = `${initial}\n\n[^detail]: Footnote detail`;
    const props = {
      animation: "none" as const,
      final: false,
      smoothStreaming: false as const,
      streamId: "markdown-stream-tail-footnote-definition-test",
    };
    const { rerender } = render(<MarkdownStream {...props} content={initial} />);

    rerender(<MarkdownStream {...props} content={appended} />);

    expect(screen.getByRole("link", { name: "[detail]" })).toBeInTheDocument();
    expect(screen.queryByText("Footnote detail")).not.toBeInTheDocument();
  });

  it("keeps streaming code syntax-highlighted as its content grows", async () => {
    // The filename/code context requires full-document parsing even when only
    // the suffix grows. Re-parsing must not restart an already visible highlighter.
    const initial = "下面是代码：\n\n```ts\nconst streamed = true";
    const props = {
      animation: "none" as const,
      final: false,
      smoothStreaming: false as const,
      streamId: "markdown-stream-code-fallback-animation-test",
    };
    const { container, rerender } = render(
      <MarkdownStream {...props} content={initial} />
    );

    await waitFor(() => {
      expect(
        container.querySelector(
          ".code-block-render:not(.code-block-render-pending) code"
        )
      ).toHaveTextContent("const streamed = true");
    });
    const highlighted = container.querySelector(".code-block-render:not(.hidden)");
    for (const content of [
      `${initial}\nconst next = 2`,
      `${initial}\nconst next = 2\n\`\`\`\n\n后续说明`,
      `${initial}\nconst next = 2\n\`\`\`\n\n后续说明继续增长`,
    ]) {
      rerender(<MarkdownStream {...props} content={content} />);
      expect(container.querySelector(".code-block-render:not(.hidden)")).toBe(
        highlighted
      );
      expect(container.querySelector(".code-fallback-plain")).toBeNull();
      await waitFor(() => {
        expect(highlighted).toHaveTextContent("const next = 2");
      });
    }
  });
});

describe("Chinese bold labels", () => {
  const content = [
    "- **做什么：**它是模型。",
    "- **和普通大模型有什么不同：**它返回结构化结果。",
    "- **为什么引人关注：**主打速度和成本。",
    "- **怎么用：**发布说明。",
  ].join("\n");

  it("renders each label in bold through streaming completion", () => {
    const { container, rerender } = render(
      <MarkdownStream content={content} final={false} />
    );
    const assertLabels = () => {
      expect(
        Array.from(container.querySelectorAll("strong"), (node) => node.textContent)
      ).toEqual([
        "做什么：",
        "和普通大模型有什么不同：",
        "为什么引人关注：",
        "怎么用：",
      ]);
      expect(container.textContent).not.toContain("**");
      expect(container.textContent).toContain("做什么：它是模型。");
    };
    assertLabels();
    rerender(<MarkdownStream content={content} final />);
    assertLabels();
  });

  it("renders the same labels through compiled document nodes", () => {
    const nodes = createMarkdownStreamDocumentNodes([
      { type: "markdown", text: content },
    ]);
    const { container } = render(<MarkdownStream nodes={nodes} final />);
    expect(container.querySelectorAll("strong")).toHaveLength(4);
    expect(container.textContent).not.toContain("**");
  });
});

describe("KaTeX chemistry and inline display math", () => {
  it("renders mhchem chemical formulas without KaTeX errors", () => {
    const { container } = render(
      <MarkdownStream content={"Water is $\\ce{H2O}$."} final />
    );
    expect(container.querySelector(".katex")).not.toBeNull();
    expect(container.querySelector(".katex-error")).toBeNull();
    expect(container.textContent).toContain("H");
    expect(container.textContent).toContain("O");
  });

  it("renders inline math nodes with $$ markup in KaTeX displayMode", () => {
    const nodes = [
      {
        type: "paragraph",
        raw: "$$E = mc^2$$ and $a + b$",
        children: [
          {
            type: "math_inline",
            raw: "$$E = mc^2$$",
            content: "E = mc^2",
            markup: "$$",
            loading: false,
          },
          { type: "text", raw: " and ", content: " and " },
          {
            type: "math_inline",
            raw: "$a + b$",
            content: "a + b",
            markup: "$",
            loading: false,
          },
        ],
      },
    ] as Parameters<typeof MarkdownStream>[0]["nodes"];
    const { container } = render(<MarkdownStream nodes={nodes} final />);
    const wrappers = container.querySelectorAll(".math-inline");
    expect(wrappers).toHaveLength(2);
    expect(wrappers[0]!.querySelector(".katex-display")).not.toBeNull();
    expect(wrappers[1]!.querySelector(".katex-display")).toBeNull();
  });
});
