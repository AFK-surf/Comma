import { act, fireEvent, render, screen, waitFor } from "@comma/test-utils/render";
import { Profiler, useState } from "react";
import { describe, expect, it, vi } from "vitest";
import {
  getCustomNodeComponents,
  MarkdownDocumentRenderer,
  removeCustomComponents,
  setCustomComponents,
  type BaseNode,
  type CustomComponentMap,
  type NodeComponentProps,
  type ParsedNode,
  type RenderContext,
} from "../MarkdownDocumentRenderer";
import { createMarkdownStreamDocumentNodes, MarkdownStream } from "../MarkdownStream";

// A highlight resolves on promises alone, as a worker's reply would. Real Shiki
// loads its grammars with module imports, real I/O that the test clock does
// not move, so a wait on its output could end before the import does.
vi.mock("../shikiHighlightWorkerClient", () => ({
  renderCodeHighlightInWorker: async (
    code: string,
    _language: string,
    theme: string
  ) => {
    let offset = 0;
    return {
      tokens: code.split(/\r\n|\r|\n/).map((content) => {
        const token = { content, offset, color: "#4d9375" };
        offset += content.length + 1;
        return [token];
      }),
      themeName: theme,
    };
  },
}));

describe("MarkdownDocumentRenderer", () => {
  it("refreshes a custom child inside a memoized Comma quote without replacing its code", () => {
    const customId = "comma-nested-registry-updates";
    const nodes = [
      {
        type: "blockquote",
        raw: "> unchanged quote",
        children: [
          { type: "registry_probe", raw: "custom child" },
          { type: "code_block", raw: "```ts\ncode\n```", code: "code", language: "ts" },
        ],
      },
    ] as ParsedNode[];
    setCustomComponents(customId, {
      registry_probe: RegistryFirst,
      code_block: StatefulCode,
    });
    const { container, unmount } = render(
      <MarkdownStream streamId={customId} nodes={nodes} animation="none" final />
    );
    try {
      expect(container).toHaveTextContent("First component");
      fireEvent.click(screen.getByRole("button", { name: "Expand" }));
      const quote = container.querySelector("blockquote");
      const code = screen.getByRole("button", { name: "Collapse" });
      act(() =>
        setCustomComponents(customId, {
          registry_probe: RegistrySecond,
          code_block: StatefulCode,
        })
      );
      expect(container).toHaveTextContent("Second component");
      expect(container.querySelector("blockquote")).toBe(quote);
      expect(screen.getByRole("button", { name: "Collapse" })).toBe(code);
    } finally {
      unmount();
      removeCustomComponents(customId);
    }
  });

  it("observes late scoped registration, replacement and removal", () => {
    const customId = "document-registry-updates";
    const nodes = [{ type: "registry_probe", raw: "Fallback content" }] as ParsedNode[];
    const { container, unmount } = render(
      <section>
        <MarkdownDocumentRenderer customId={customId} nodes={nodes} />
      </section>
    );
    const surface = container.querySelector("section")!;
    try {
      expect(surface).toHaveTextContent("Unsupported node type: registry_probe");
      act(() => setCustomComponents(customId, { registry_probe: RegistryFirst }));
      expect(surface).toHaveTextContent("First component");
      act(() => setCustomComponents(customId, { registry_probe: RegistrySecond }));
      expect(surface).toHaveTextContent("Second component");
      act(() => removeCustomComponents(customId));
      expect(surface).toHaveTextContent("Unsupported node type: registry_probe");
    } finally {
      unmount();
      removeCustomComponents(customId);
    }
  });

  it("keeps local overrides and unchanged code state while scoped mappings change", () => {
    const customId = "document-registry-local-priority";
    const nodes = [
      { type: "registry_probe", raw: "probe" },
      { type: "local_probe", raw: "local" },
      { type: "code_block", raw: "```ts\ncode\n```", code: "code", language: "ts" },
    ] as ParsedNode[];
    setCustomComponents(customId, {
      registry_probe: RegistryFirst,
      local_probe: RegistryFirst,
    });
    const { container, unmount } = render(
      <MarkdownDocumentRenderer
        nodes={nodes}
        customId={customId}
        customComponents={{ local_probe: RegistryLocal, code_block: StatefulCode }}
      />
    );
    try {
      fireEvent.click(screen.getByRole("button", { name: "Expand" }));
      const code = screen.getByRole("button", { name: "Collapse" });
      act(() =>
        setCustomComponents(customId, {
          registry_probe: RegistrySecond,
          local_probe: RegistrySecond,
        })
      );
      expect(container).toHaveTextContent("Second component");
      expect(container).toHaveTextContent("Local component");
      expect(screen.getByRole("button", { name: "Collapse" })).toBe(code);
      act(() => removeCustomComponents(customId));
      expect(container).toHaveTextContent("Unsupported node type: registry_probe");
      expect(container).toHaveTextContent("Local component");
      expect(screen.getByRole("button", { name: "Collapse" })).toBe(code);
    } finally {
      unmount();
      removeCustomComponents(customId);
    }
  });

  it("routes late global language components through the original document scope", () => {
    const globalComponents = { ...getCustomNodeComponents() };
    const customId = "document-registry-global-language";
    const nodes = [
      {
        type: "code_block",
        language: "TS:title",
        raw: "```TS:title\nconst ready = true;\n```",
        code: "const ready = true;",
      },
    ] as ParsedNode[];
    const { container, unmount } = render(
      <MarkdownDocumentRenderer
        customId={customId}
        nodes={nodes}
        customComponents={{ code_block: StatefulCode }}
      />
    );
    try {
      expect(screen.getByRole("button", { name: "Expand" })).toBeVisible();
      act(() =>
        setCustomComponents({ ...globalComponents, typescript: GlobalLanguage })
      );
      expect(container).toHaveTextContent(`Global language in ${customId}`);
      act(() => setCustomComponents(customId, { typescript: ScopedLanguage }));
      expect(container).toHaveTextContent(`Scoped language in ${customId}`);
      act(() => removeCustomComponents(customId));
      expect(container).toHaveTextContent(`Global language in ${customId}`);
      act(() => setCustomComponents(globalComponents));
      expect(screen.getByRole("button", { name: "Expand" })).toBeVisible();
    } finally {
      unmount();
      removeCustomComponents(customId);
      setCustomComponents(globalComponents);
    }
  });

  it.each(["content", "nodes"] as const)(
    "keeps expanded code through same-document replacement and final trim via %s",
    async (input) => {
      const code = Array.from(
        { length: 40 },
        (_, index) => `const value${index} = ${index};`
      ).join("\n");
      const initial = `Initial explanation.\n\n\`\`\`ts\n${code}\n\`\`\`\n\nTail  `;
      const replacement = initial.replace(
        "Initial explanation.",
        "Rewritten explanation."
      );
      const inputProps = (content: string) =>
        input === "content"
          ? { content }
          : {
              nodes: createMarkdownStreamDocumentNodes([
                { type: "markdown", text: content },
              ]),
            };
      const props = { animation: "none" as const, streamId: `replacement-${input}` };
      const { container, rerender } = render(
        <MarkdownStream {...props} {...inputProps(initial)} />
      );
      fireEvent.click(await screen.findByRole("button", { name: /Expand/ }));
      await waitFor(() =>
        expect(
          container.querySelector(".code-block-render .shiki:not(.shiki-fallback)")
        ).toHaveTextContent("const value39 = 39;")
      );
      const codeBlock = container.querySelector(".code-block-render");
      for (const [content, final] of [
        [replacement, false],
        [replacement.trimEnd(), true],
      ] as const) {
        rerender(<MarkdownStream {...props} {...inputProps(content)} final={final} />);
        expect(container).toHaveTextContent("Rewritten explanation.");
        expect(container.querySelector(".code-block-render")).toBe(codeBlock);
        expect(screen.getByRole("button", { name: /Collapse/ })).toBeVisible();
        expect(container.querySelector(".code-fallback-plain")).toBeNull();
      }
    }
  );
  it.each([
    ["quote", "> [Guide][guide]\n>\n> ```ts\n> const ready = true;\n> ```"],
    ["list", "- [Guide][guide]\n\n  ```ts\n  const ready = true;\n  ```"],
  ])(
    "updates a reference inside a %s without replacing its code block",
    async (_kind, source) => {
      const initial = `${source}\n\nTail`;
      const props = {
        animation: "none" as const,
        final: false,
        smoothStreaming: false as const,
        streamId: `nested-reference-${_kind}`,
      };
      const { container, rerender } = render(
        <MarkdownStream {...props} content={initial} />
      );
      await waitFor(() => {
        expect(
          container.querySelector(".code-block-render .shiki:not(.shiki-fallback)")
        ).toBeTruthy();
      });
      const block = container.querySelector(".code-block-render");
      rerender(
        <MarkdownStream
          {...props}
          content={`${initial}\n\n[guide]: https://example.com/guide`}
        />
      );
      expect(screen.getByRole("link", { name: "Guide" })).toHaveAttribute(
        "href",
        "https://example.com/guide"
      );
      expect(container.querySelector(".code-block-render")).toBe(block);
      expect(block).toBeVisible();
      expect(container.querySelector(".code-fallback-plain")).toBeNull();
    }
  );

  it("updates deeply changed nodes with identical raw text while retaining sibling state", () => {
    const components = { code_block: StatefulCode };
    const props = {
      customComponents: components,
      customId: "direct-nodes",
      final: false,
    };
    const { rerender } = render(
      <MarkdownDocumentRenderer
        {...props}
        nodes={makeNodes("https://example.com/one")}
      />
    );
    fireEvent.click(screen.getByRole("button", { name: "Expand" }));
    const code = screen.getByTestId("stateful-code");
    rerender(
      <MarkdownDocumentRenderer
        {...props}
        nodes={makeNodes("https://example.com/two")}
      />
    );
    expect(screen.getByRole("link", { name: "Guide" })).toHaveAttribute(
      "href",
      "https://example.com/two"
    );
    expect(screen.getByTestId("stateful-code")).toBe(code);
    expect(screen.getByRole("button", { name: "Collapse" })).toBeVisible();
  });

  it("keeps the same content slot when switching between content and nodes scheduling", () => {
    const nodes = [
      {
        type: "code_block",
        raw: "same code",
        code: "const ready = true;",
        language: "ts",
        loading: false,
      },
    ] as ParsedNode[];
    const customComponents = { code_block: StatefulCode };
    const { container, rerender } = render(
      <MarkdownDocumentRenderer
        nodes={nodes}
        customComponents={customComponents}
        sourceMode="content"
      />
    );
    fireEvent.click(screen.getByRole("button", { name: "Expand" }));
    const surface = container.querySelector(".markdown-renderer");
    const code = screen.getByTestId("stateful-code");
    rerender(
      <MarkdownDocumentRenderer
        nodes={nodes}
        customComponents={customComponents}
        sourceMode="nodes"
      />
    );
    expect(container.querySelector(".markdown-renderer")).toBe(surface);
    expect(screen.getByTestId("stateful-code")).toBe(code);
    expect(screen.getByRole("button", { name: "Collapse" })).toBeVisible();
  });

  it("shares stable context within a document and resets text history for a new document", () => {
    const contexts: RenderContext[] = [];
    const onCopy = vi.fn();
    function ContextProbe({ ctx }: NodeComponentProps) {
      contexts.push(ctx!);
      return <button onClick={() => ctx?.events.onCopy?.("copied")}>Copy probe</button>;
    }
    const customComponents = { probe: ContextProbe };
    const props = {
      customComponents,
      customId: "context",
      htmlPolicy: "escape" as const,
      isDark: true,
      codeBlockDarkTheme: "vitesse-dark",
      onCopy,
    };
    const nodes = [{ type: "probe", raw: "a" }] as ParsedNode[];
    const { rerender } = render(
      <MarkdownDocumentRenderer {...props} indexKey="first" nodes={nodes} />
    );
    const first = contexts.at(-1)!;
    first.textStreamState!.set("text-path", "seen");
    rerender(
      <MarkdownDocumentRenderer
        {...props}
        indexKey="first"
        nodes={[{ type: "probe", raw: "b" } as BaseNode]}
      />
    );
    const latest = contexts.at(-1)!;
    expect(latest).toBe(first);
    expect(latest.textStreamState!.get("text-path")).toBe("seen");
    expect(latest).toMatchObject({
      isDark: true,
      htmlPolicy: "escape",
      codeBlockThemes: { darkTheme: "vitesse-dark" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Copy probe" }));
    expect(onCopy).toHaveBeenCalledWith("copied");
    rerender(<MarkdownDocumentRenderer {...props} indexKey="second" nodes={nodes} />);
    expect(contexts.at(-1)!.textStreamState).not.toBe(first.textStreamState);
    expect(contexts.at(-1)!.textStreamState!.size).toBe(0);
  });

  it("keeps the CSS slots and one cursor for the last live root, then removes it at final", () => {
    const nodes = ["first", "second"].map((content) => ({
      type: "paragraph",
      raw: content,
      children: [{ type: "text", content, raw: content }],
    })) as ParsedNode[];
    const { container, rerender } = render(
      <MarkdownDocumentRenderer nodes={nodes} typewriter liveRootStart={1} />
    );
    expect(container.querySelectorAll(".markdown-renderer")).toHaveLength(1);
    expect(
      container.querySelectorAll(".markdown-renderer > .node-slot > .node-content")
    ).toHaveLength(2);
    expect(container.querySelectorAll(".typewriter-cursor")).toHaveLength(1);
    rerender(
      <MarkdownDocumentRenderer nodes={nodes} typewriter final liveRootStart={1} />
    );
    expect(container.querySelectorAll(".typewriter-cursor")).toHaveLength(0);
  });

  it("delegates hover notifications only from document nodes", () => {
    const onMouseOver = vi.fn();
    const onMouseOut = vi.fn();
    const nodes = [{ type: "text", raw: "text", content: "text" }] as ParsedNode[];
    const { container } = render(
      <MarkdownDocumentRenderer
        nodes={nodes}
        onMouseOver={onMouseOver}
        onMouseOut={onMouseOut}
      />
    );
    const surface = container.querySelector(".markdown-renderer")!;
    fireEvent.mouseOver(surface);
    fireEvent.mouseOut(surface);
    expect(onMouseOver).not.toHaveBeenCalled();
    expect(onMouseOut).not.toHaveBeenCalled();
    fireEvent.mouseOver(screen.getByText("text"));
    fireEvent.mouseOut(screen.getByText("text"));
    expect(onMouseOver).toHaveBeenCalledOnce();
    expect(onMouseOut).toHaveBeenCalledOnce();
  });

  it("preserves explicit zero initial budget and incremental batches for nodes", async () => {
    const scheduler = controlledScheduling();
    try {
      const nodes = textNodes(5);
      const options = {
        initialRenderBatchSize: 0,
        renderBatchSize: 2,
        maxLiveNodes: 0,
      };
      const { container } = render(
        <section data-testid="document">
          <MarkdownDocumentRenderer nodes={nodes} {...options} />
        </section>
      );
      const count = () => container.querySelectorAll(".node-content").length;
      expect(count()).toBe(0);
      await scheduler.tick();
      expect(count()).toBe(2);
      await scheduler.tick();
      expect(count()).toBe(4);
      await scheduler.tick();
      expect(count()).toBe(5);
    } finally {
      scheduler.restore();
    }
  });

  it("preserves the distinct default content and nodes visibility budgets", () => {
    const scheduler = controlledScheduling();
    try {
      const nodes = textNodes(48);
      const { container } = render(
        <>
          <section>
            <MarkdownDocumentRenderer nodes={nodes} sourceMode="nodes" />
          </section>
          <section>
            <MarkdownDocumentRenderer nodes={nodes} sourceMode="content" />
          </section>
        </>
      );
      expect(
        Array.from(
          container.querySelectorAll("section"),
          (section) => section.querySelectorAll(".node-content").length
        )
      ).toEqual([40, 48]);
    } finally {
      scheduler.restore();
    }
  });

  it("keeps long content fully mounted instead of acquiring a virtual window", () => {
    const scheduler = controlledScheduling();
    try {
      const nodes = textNodes(325);
      const { container } = render(
        <section>
          <MarkdownDocumentRenderer nodes={nodes} sourceMode="content" />
        </section>
      );
      expect(container.querySelectorAll(".node-content")).toHaveLength(325);
      expect(container.querySelector(".virtualized")).toBeNull();
    } finally {
      scheduler.restore();
    }
  });

  it("renders a newly introduced root mapping without warnings", () => {
    const errors = vi.spyOn(console, "error").mockImplementation(() => {});
    const { container, rerender } = render(
      <MarkdownDocumentRenderer nodes={textNodes(1)} />
    );
    const surface = container.querySelector(".markdown-renderer");
    rerender(
      <MarkdownDocumentRenderer
        nodes={[
          ...textNodes(1),
          { type: "new_root", raw: "New root content" } as BaseNode,
        ]}
        customComponents={{ new_root: NewRoot }}
      />
    );
    expect(container.querySelector("aside")).toHaveTextContent("New root content");
    expect(container.querySelector(".markdown-renderer")).toBe(surface);
    expect(errors.mock.calls.flat().join(" ")).not.toMatch(
      /Cannot update.*while rendering/
    );
  });

  it("re-renders only the document whose registry scope changed", () => {
    const renders = { first: 0, second: 0 };
    const count = (id: string) => renders[id as keyof typeof renders]++;
    const controls = { addRoot: () => {}, remove: () => {} };
    function FirstDocument() {
      const [nodes, setNodes] = useState(textNodes(1));
      const [mounted, setMounted] = useState(true);
      controls.addRoot = () =>
        setNodes([...textNodes(1), { type: "new_root", raw: "New root" } as BaseNode]);
      controls.remove = () => setMounted(false);
      return mounted ? (
        <MarkdownDocumentRenderer
          customId="first-document"
          nodes={nodes}
          customComponents={{ new_root: NewRoot }}
        />
      ) : null;
    }
    const secondId = "second-document";
    const { container, unmount } = render(
      <>
        <Profiler id="first" onRender={count}>
          <section>
            <FirstDocument />
          </section>
        </Profiler>
        <Profiler id="second" onRender={count}>
          <section>
            <MarkdownDocumentRenderer
              customId={secondId}
              nodes={[{ type: "registry_probe", raw: "probe" } as BaseNode]}
            />
          </section>
        </Profiler>
      </>
    );
    const [first, second] = container.querySelectorAll("section");
    try {
      // Each renderer mounts after its layout scope is registered.
      expect(first).toHaveTextContent("root 0");
      expect(second).toHaveTextContent("Unsupported node type: registry_probe");
      let seen = { ...renders };
      // A new root type re-registers the first document's layout scope.
      act(() => controls.addRoot());
      expect(first!.querySelector("aside")).toHaveTextContent("New root");
      expect(renders.second).toBe(seen.second);
      seen = { ...renders };
      act(() => setCustomComponents(secondId, { registry_probe: RegistryFirst }));
      expect(second).toHaveTextContent("First component");
      expect(renders.first).toBe(seen.first);
      seen = { ...renders };
      act(() => controls.remove());
      expect(first).toBeEmptyDOMElement();
      expect(renders.second).toBe(seen.second);
    } finally {
      unmount();
      removeCustomComponents(secondId);
    }
  });

  it("picks up a later global registration in a document without a customId", () => {
    const globalComponents = { ...getCustomNodeComponents() };
    const nodes = [{ type: "registry_probe", raw: "probe" }] as ParsedNode[];
    const { container, unmount } = render(<MarkdownDocumentRenderer nodes={nodes} />);
    try {
      expect(container).toHaveTextContent("Unsupported node type: registry_probe");
      act(() =>
        setCustomComponents({ ...globalComponents, registry_probe: RegistryFirst })
      );
      expect(container).toHaveTextContent("First component");
    } finally {
      unmount();
      setCustomComponents(globalComponents);
    }
  });

  it("does not re-render documents for a scope registered and removed elsewhere", () => {
    const renders = { scoped: 0, unscoped: 0 };
    const count = (id: string) => renders[id as keyof typeof renders]++;
    const { unmount } = render(
      <>
        <Profiler id="scoped" onRender={count}>
          <MarkdownDocumentRenderer
            customId="untouched-document"
            nodes={textNodes(1)}
          />
        </Profiler>
        <Profiler id="unscoped" onRender={count}>
          <MarkdownDocumentRenderer nodes={textNodes(1)} />
        </Profiler>
      </>
    );
    try {
      const seen = { ...renders };
      act(() => {
        setCustomComponents("unrelated-scope", { registry_probe: RegistryFirst });
        removeCustomComponents("unrelated-scope");
      });
      expect(renders).toEqual(seen);
    } finally {
      unmount();
      removeCustomComponents("unrelated-scope");
    }
  });

  it.each([
    [
      "the global id",
      (map: CustomComponentMap) => setCustomComponents("__global__", map),
    ],
    ["a bare mapping", (map: CustomComponentMap) => setCustomComponents(map)],
  ] as const)(
    "delivers a global registration by %s to every document",
    (_form, register) => {
      const globalComponents = { ...getCustomNodeComponents() };
      const nodes = [{ type: "registry_probe", raw: "probe" }] as ParsedNode[];
      const { container, unmount } = render(
        <>
          <section>
            <MarkdownDocumentRenderer customId="global-first" nodes={nodes} />
          </section>
          <section>
            <MarkdownDocumentRenderer customId="global-second" nodes={nodes} />
          </section>
        </>
      );
      const surfaces = [...container.querySelectorAll("section")];
      try {
        for (const surface of surfaces)
          expect(surface).toHaveTextContent("Unsupported node type: registry_probe");
        act(() => register({ ...globalComponents, registry_probe: RegistryFirst }));
        for (const surface of surfaces)
          expect(surface).toHaveTextContent("First component");
      } finally {
        unmount();
        setCustomComponents(globalComponents);
      }
    }
  );

  it("keeps explicit content zero-budget behavior", async () => {
    const scheduler = controlledScheduling();
    try {
      const nodes = textNodes(3);
      const options = {
        initialRenderBatchSize: 0,
        renderBatchSize: 2,
        maxLiveNodes: 0,
      };
      const { container, rerender } = render(
        <section>
          <MarkdownDocumentRenderer nodes={nodes} sourceMode="content" {...options} />
        </section>
      );
      const count = () => container.querySelectorAll(".node-content").length;
      expect(count()).toBe(0);
      await scheduler.tick();
      expect(count()).toBe(3);
      const grown = textNodes(4);
      rerender(
        <section>
          <MarkdownDocumentRenderer nodes={grown} sourceMode="content" {...options} />
        </section>
      );
      expect(count()).toBe(3);
      await scheduler.tick();
      expect(count()).toBe(4);
    } finally {
      scheduler.restore();
    }
  });

  it("retains bounded live windows when maxLiveNodes is set", () => {
    const nodes = textNodes(12);
    const { container } = render(
      <MarkdownDocumentRenderer nodes={nodes} maxLiveNodes={4} liveNodeBuffer={1} />
    );
    expect(container.querySelector(".markdown-renderer")).toHaveClass("virtualized");
    expect(container.querySelectorAll(".node-slot").length).toBeLessThanOrEqual(4);
    expect(container.querySelectorAll(".node-spacer")).toHaveLength(2);
  });

  it("mounts earlier slots when scrolled back to the top and preserves spacer heights", () => {
    const nodes = textNodes(12);
    const { container } = render(
      <div data-testid="scroll-host" style={{ height: "200px", overflowY: "auto" }}>
        <MarkdownDocumentRenderer nodes={nodes} maxLiveNodes={4} />
      </div>
    );
    const scrollHost = container.querySelector<HTMLElement>(
      '[data-testid="scroll-host"]'
    )!;
    const spacers = () =>
      container.querySelectorAll<HTMLElement>(".markdown-renderer > .node-spacer");

    // Starts at the top (slots 0..3) when scrollTop is 0, with non-zero bottom spacer height.
    expect(container).toHaveTextContent("root 0");
    expect(container).not.toHaveTextContent("root 11");
    expect(Number.parseInt(spacers()[0]!.style.height, 10)).toBe(0);
    expect(Number.parseInt(spacers()[1]!.style.height, 10)).toBeGreaterThan(0);

    // Scrolling down mounts the tail slot and shifts height to the top spacer.
    act(() => {
      scrollHost.scrollTop = 1000;
      scrollHost.dispatchEvent(new Event("scroll"));
    });
    expect(container).toHaveTextContent("root 11");
    expect(container).not.toHaveTextContent("root 0");
    expect(Number.parseInt(spacers()[0]!.style.height, 10)).toBeGreaterThan(0);

    // Scrolling back to the top remounts the first slot.
    act(() => {
      scrollHost.scrollTop = 0;
      scrollHost.dispatchEvent(new Event("scroll"));
    });
    expect(container).toHaveTextContent("root 0");
    expect(container).not.toHaveTextContent("root 11");
  });
});

function RegistryFirst() {
  return <b>First component</b>;
}

function RegistrySecond() {
  return <b>Second component</b>;
}

function RegistryLocal() {
  return <i>Local component</i>;
}

function GlobalLanguage({ customId }: NodeComponentProps) {
  return <b>Global language in {customId}</b>;
}

function ScopedLanguage({ customId }: NodeComponentProps) {
  return <b>Scoped language in {customId}</b>;
}

function StatefulCode() {
  const [expanded, setExpanded] = useState(false);
  return (
    <div data-testid="stateful-code">
      <pre>const ready = true;</pre>
      <button onClick={() => setExpanded((value) => !value)}>
        {expanded ? "Collapse" : "Expand"}
      </button>
    </div>
  );
}

const makeNodes = (href: string): BaseNode[] => [
  {
    type: "blockquote",
    raw: "same source",
    children: [
      {
        type: "paragraph",
        raw: "same paragraph",
        children: [
          {
            type: "link",
            raw: "same link",
            href,
            text: "Guide",
            children: [{ type: "text", raw: "Guide", content: "Guide" }],
          },
        ],
      },
      {
        type: "code_block",
        raw: "same code",
        code: "const ready = true;",
        language: "ts",
        loading: false,
      },
    ],
  } as BaseNode,
];

function textNodes(count: number): BaseNode[] {
  return Array.from({ length: count }, (_, index) => ({
    type: "text",
    raw: `root ${index}`,
    content: `root ${index}`,
  })) as ParsedNode[];
}

function controlledScheduling() {
  let nextId = 0;
  const frames = new Map<number, FrameRequestCallback>();
  vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => {
    const id = ++nextId;
    frames.set(id, callback);
    return id;
  });
  vi.stubGlobal("cancelAnimationFrame", (id: number) => frames.delete(id));
  return {
    async tick() {
      const callbacks = [...frames.values()];
      frames.clear();
      await act(async () => {
        for (const callback of callbacks) callback(0);
      });
    },
    restore() {
      vi.unstubAllGlobals();
    },
  };
}

function NewRoot({ node }: NodeComponentProps<BaseNode>) {
  return <aside>{node.raw}</aside>;
}
