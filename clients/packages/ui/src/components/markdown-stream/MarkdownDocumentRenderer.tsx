import type { MarkdownNode } from "@comma/core/markdown";
import {
  type ComponentType,
  type MouseEvent,
  type ReactNode,
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import { uiClock } from "../../clock";
import {
  markdownPresentationSlots,
  type MarkdownBlockPresentation,
  type MarkdownPresentationSlot,
} from "./blockPresentation";

export type BaseNode = MarkdownNode;
export type ParsedNode = MarkdownNode;

export interface RenderContext {
  customId?: string;
  indexKey?: string | number;
  isDark?: boolean;
  typewriter?: boolean;
  fade?: boolean;
  textStreamState?: Map<string, string>;
  streamRenderVersion?: number;
  customHtmlTags?: readonly string[];
  htmlPolicy?: "escape" | "render";
  showTooltips?: boolean;
  renderCodeBlocksAsPre?: boolean;
  codeBlockStream?: boolean;
  codeBlockProps?: Record<string, unknown>;
  mermaidProps?: Record<string, unknown>;
  d2Props?: Record<string, unknown>;
  infographicProps?: Record<string, unknown>;
  codeBlockThemes?: {
    themes?: unknown;
    darkTheme?: string;
    lightTheme?: string;
    langs?: readonly string[];
    monacoOptions?: Record<string, unknown>;
    minWidth?: string | number;
    maxWidth?: string | number;
  };
  events: {
    onCopy?: (code: string) => void;
    onHandleArtifactClick?: (payload: unknown) => void;
  };
  customComponents?: CustomComponentMap;
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any
export interface NodeComponentProps<TNode = any> {
  node: TNode;
  indexKey?: string | number | undefined;
  customId?: string | undefined;
  ctx?: RenderContext | undefined;
  renderNode?: RenderNodeFn | undefined;
  children?: ReactNode;
}

export type RenderNodeFn = (
  node: ParsedNode,
  key: string | number,
  ctx: RenderContext
) => ReactNode;

// eslint-disable-next-line @typescript-eslint/no-explicit-any
export type CustomComponentMap = Record<string, ComponentType<NodeComponentProps<any>>>;

export interface NodeRendererProps {
  content?: string;
  nodes?: readonly BaseNode[];
  customId?: string;
  indexKey?: string | number;
  isDark?: boolean;
  final?: boolean;
  typewriter?: boolean;
  fade?: boolean;
  smoothStreaming?: boolean | "auto" | undefined;
  customHtmlTags?: readonly string[];
  htmlPolicy?: "escape" | "render";
  showTooltips?: boolean;
  renderCodeBlocksAsPre?: boolean;
  codeBlockStream?: boolean;
  codeBlockProps?: Record<string, unknown>;
  mermaidProps?: Record<string, unknown>;
  d2Props?: Record<string, unknown>;
  infographicProps?: Record<string, unknown>;
  themes?: unknown;
  codeBlockDarkTheme?: string;
  codeBlockLightTheme?: string;
  langs?: readonly string[];
  codeBlockMonacoOptions?: Record<string, unknown>;
  codeBlockMinWidth?: string | number;
  codeBlockMaxWidth?: string | number;
  batchRendering?: boolean;
  initialRenderBatchSize?: number;
  renderBatchSize?: number;
  maxLiveNodes?: number;
  liveNodeBuffer?: number;
  onCopy?: (code: string) => void;
  onHandleArtifactClick?: (payload: unknown) => void;
  onMouseOver?: (event: MouseEvent<HTMLDivElement>) => void;
  onMouseOut?: (event: MouseEvent<HTMLDivElement>) => void;
}

const GLOBAL_SCOPE = "__global__";
let globalComponents: CustomComponentMap = {};
const scopedComponents = new Map<string, CustomComponentMap>();
const scopeRevisions = new Map<string, number>();
let globalRevision = 0;
const listeners = new Set<() => void>();

function notifyRegistry() {
  for (const listener of listeners) listener();
}

export function setCustomComponents(
  scopeOrMap: string | CustomComponentMap,
  maybeMap?: CustomComponentMap
): void {
  if (typeof scopeOrMap === "string") {
    if (scopeOrMap === GLOBAL_SCOPE) {
      globalComponents = { ...maybeMap };
      globalRevision += 1;
    } else {
      scopedComponents.set(scopeOrMap, { ...maybeMap });
      scopeRevisions.set(scopeOrMap, (scopeRevisions.get(scopeOrMap) ?? 0) + 1);
    }
  } else {
    globalComponents = { ...scopeOrMap };
    globalRevision += 1;
  }
  notifyRegistry();
}

export function removeCustomComponents(scope?: string): void {
  if (!scope || scope === GLOBAL_SCOPE) {
    globalComponents = {};
    globalRevision += 1;
  } else if (scopedComponents.delete(scope)) {
    scopeRevisions.set(scope, (scopeRevisions.get(scope) ?? 0) + 1);
  } else {
    return;
  }
  notifyRegistry();
}

export function getCustomNodeComponents(scope?: string): CustomComponentMap {
  if (!scope || scope === GLOBAL_SCOPE) return { ...globalComponents };
  const scoped = scopedComponents.get(scope);
  return scoped ? { ...globalComponents, ...scoped } : { ...globalComponents };
}

export function subscribeCustomComponents(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

export function getCustomComponentsRevision(scope?: string): string {
  const scopeRev =
    scope && scope !== GLOBAL_SCOPE ? (scopeRevisions.get(scope) ?? 0) : 0;
  return `${globalRevision}:${scopeRev}`;
}

const LANGUAGE_ALIASES: Record<string, string> = {
  js: "javascript",
  ts: "typescript",
  py: "python",
  rb: "ruby",
  sh: "bash",
  yml: "yaml",
};

function resolveCodeLanguageKey(node: ParsedNode): string {
  const raw = String((node as { language?: unknown }).language ?? "")
    .trim()
    .split(/\s+/)[0]!
    .split(":")[0]!
    .toLowerCase();
  if (!raw) return "";
  return LANGUAGE_ALIASES[raw] ?? raw;
}

export function renderNode(
  node: ParsedNode,
  key: string | number,
  ctx: RenderContext
): ReactNode {
  const components = ctx.customComponents;
  let Component: ComponentType<NodeComponentProps> | undefined;
  if (node.type === "code_block" && components) {
    const langKey = resolveCodeLanguageKey(node);
    if (langKey && components[langKey]) {
      Component = components[langKey];
    } else {
      Component = components.code_block;
    }
  } else if (components) {
    Component = components[node.type];
  }
  if (!Component) {
    return (
      <div key={key} className="unknown-node">
        Unsupported node type: {node.type}
      </div>
    );
  }
  return (
    <Component
      key={key}
      node={node}
      indexKey={key}
      customId={ctx.customId}
      ctx={ctx}
      renderNode={renderNode}
    />
  );
}

type PresentationProps = Omit<NodeRendererProps, "content" | "nodes">;

export interface MarkdownDocumentRendererProps extends PresentationProps {
  nodes: readonly BaseNode[];
  customComponents?: CustomComponentMap;
  /** Content previously scheduled each root independently; nodes scheduled one tree. */
  sourceMode?: "content" | "nodes";
  /** First root that is still receiving visible text. Earlier roots stay settled. */
  liveRootStart?: number;
  /** Comma's presentation contexts wrap each root without owning its React identity. */
  wrapRoot?: (element: ReactNode, index: number) => ReactNode;
  /** Group prose roots and isolate rich blocks without splitting the document. */
  blockPresentation?: MarkdownBlockPresentation;
  /** True when the host renders relative document images directly. */
  hasPictureRenderer?: boolean;
  /** Reports whether bubble presentation currently holds a standalone table slot. */
  onTablePresenceChange?: ((present: boolean) => void) | undefined;
}

/**
 * Direct React renderer over `@comma/core/markdown`'s parsed AST.
 * One owner for the parsed tree, its presentation slots, and its streaming state.
 */
export function MarkdownDocumentRenderer({
  nodes,
  customComponents,
  sourceMode = "nodes",
  liveRootStart = 0,
  wrapRoot,
  blockPresentation = "document",
  hasPictureRenderer = false,
  onTablePresenceChange,
  ...props
}: MarkdownDocumentRendererProps) {
  const generatedId = useId();
  const documentKey = `${props.customId ?? generatedId}:${props.indexKey ?? "document"}`;
  const documentState = useRef({ key: documentKey, text: new Map<string, string>() });
  if (documentState.current.key !== documentKey) {
    documentState.current = { key: documentKey, text: new Map<string, string>() };
  }
  const textStreamState = documentState.current.text;
  const versionRef = useRef({ nodes, version: 0 });
  if (versionRef.current.nodes !== nodes) {
    versionRef.current = { nodes, version: versionRef.current.version + 1 };
  }

  const callerId = props.customId;
  const readRevision = useCallback(
    () => getCustomComponentsRevision(callerId),
    [callerId]
  );
  const registryRevision = useSyncExternalStore(
    subscribeCustomComponents,
    readRevision,
    readRevision
  );

  const resolvedComponents = useMemo<CustomComponentMap>(
    () => ({
      ...getCustomNodeComponents(callerId),
      ...customComponents,
    }),
    // registryRevision versions what getCustomNodeComponents reads.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [callerId, customComponents, registryRevision]
  );

  const context = useMemo<RenderContext>(
    () => ({
      ...(props.customId === undefined ? {} : { customId: props.customId }),
      indexKey: documentKey,
      ...(props.isDark === undefined ? {} : { isDark: props.isDark }),
      typewriter: false,
      fade: props.fade ?? false,
      textStreamState,
      ...(props.customHtmlTags === undefined
        ? {}
        : { customHtmlTags: props.customHtmlTags }),
      htmlPolicy: props.htmlPolicy ?? "escape",
      ...(props.showTooltips === undefined ? {} : { showTooltips: props.showTooltips }),
      ...(props.renderCodeBlocksAsPre === undefined
        ? {}
        : { renderCodeBlocksAsPre: props.renderCodeBlocksAsPre }),
      codeBlockStream: props.codeBlockStream ?? true,
      codeBlockProps: {
        ...(props.showTooltips === undefined
          ? {}
          : { showTooltips: props.showTooltips }),
        ...props.codeBlockProps,
      },
      ...(props.mermaidProps === undefined ? {} : { mermaidProps: props.mermaidProps }),
      ...(props.d2Props === undefined ? {} : { d2Props: props.d2Props }),
      ...(props.infographicProps === undefined
        ? {}
        : { infographicProps: props.infographicProps }),
      codeBlockThemes: {
        ...(props.themes === undefined ? {} : { themes: props.themes }),
        ...(props.codeBlockDarkTheme === undefined
          ? {}
          : { darkTheme: props.codeBlockDarkTheme }),
        ...(props.codeBlockLightTheme === undefined
          ? {}
          : { lightTheme: props.codeBlockLightTheme }),
        ...(props.langs === undefined ? {} : { langs: props.langs }),
        ...(props.codeBlockMonacoOptions === undefined
          ? {}
          : { monacoOptions: props.codeBlockMonacoOptions }),
        ...(props.codeBlockMinWidth === undefined
          ? {}
          : { minWidth: props.codeBlockMinWidth }),
        ...(props.codeBlockMaxWidth === undefined
          ? {}
          : { maxWidth: props.codeBlockMaxWidth }),
      },
      events: {
        ...(props.onCopy === undefined ? {} : { onCopy: props.onCopy }),
        ...(props.onHandleArtifactClick === undefined
          ? {}
          : { onHandleArtifactClick: props.onHandleArtifactClick }),
      },
      customComponents: resolvedComponents,
    }),
    [
      documentKey,
      props.codeBlockDarkTheme,
      props.codeBlockLightTheme,
      props.codeBlockMaxWidth,
      props.codeBlockMinWidth,
      props.codeBlockMonacoOptions,
      props.codeBlockProps,
      props.codeBlockStream,
      props.customHtmlTags,
      props.customId,
      props.d2Props,
      props.fade,
      props.htmlPolicy,
      props.infographicProps,
      props.isDark,
      props.langs,
      props.mermaidProps,
      props.onCopy,
      props.onHandleArtifactClick,
      props.renderCodeBlocksAsPre,
      props.showTooltips,
      props.themes,
      resolvedComponents,
      textStreamState,
    ]
  );

  const liveContext = useMemo<RenderContext>(
    () => ({ ...context, typewriter: Boolean(props.typewriter && !props.final) }),
    [context, props.final, props.typewriter]
  );

  context.streamRenderVersion = versionRef.current.version;
  liveContext.streamRenderVersion = versionRef.current.version;

  const slots = useMemo(
    () =>
      markdownPresentationSlots(nodes, blockPresentation, {
        hasPictureRenderer,
      }),
    [nodes, blockPresentation, hasPictureRenderer]
  );

  const hasTableSlot = useMemo(
    () =>
      blockPresentation === "bubbles" && slots.some((slot) => slot.kind === "table"),
    [blockPresentation, slots]
  );
  const reportedTableRef = useRef(false);
  useLayoutEffect(() => {
    if (!onTablePresenceChange) return;
    if (reportedTableRef.current === hasTableSlot) return;
    reportedTableRef.current = hasTableSlot;
    onTablePresenceChange(hasTableSlot);
  }, [onTablePresenceChange, hasTableSlot]);
  useLayoutEffect(
    () => () => {
      if (!reportedTableRef.current) return;
      reportedTableRef.current = false;
      onTablePresenceChange?.(false);
    },
    [onTablePresenceChange]
  );

  // Optional progressive batching / live-node windowing when explicitly requested.
  const totalSlots = slots.length;
  const maxLive =
    sourceMode === "content"
      ? 0
      : props.maxLiveNodes !== undefined
        ? Math.max(0, Math.trunc(props.maxLiveNodes))
        : 0;
  const isVirtualized = maxLive > 0 && totalSlots > maxLive;

  const containerRef = useRef<HTMLDivElement>(null);
  const slotHeightsRef = useRef<Map<number, number>>(new Map());
  const defaultSlotHeight = 48;
  const prevTotalSlotsRef = useRef(totalSlots);
  const [windowStart, setWindowStart] = useState(0);

  // Keep windowStart clamped within [0, totalSlots - maxLive]; when new slots
  // stream in while the reader is already at the tail, follow the tail.
  useLayoutEffect(() => {
    const prevTotal = prevTotalSlotsRef.current;
    prevTotalSlotsRef.current = totalSlots;
    if (!isVirtualized) {
      setWindowStart(0);
      return;
    }
    const maxStart = Math.max(0, totalSlots - maxLive);
    setWindowStart((prev) => {
      if (totalSlots > prevTotal && prev + maxLive >= prevTotal) {
        return maxStart;
      }
      return Math.max(0, Math.min(maxStart, prev));
    });
  }, [isVirtualized, maxLive, totalSlots]);

  const clampedWindowStart = isVirtualized
    ? Math.max(0, Math.min(totalSlots - maxLive, windowStart))
    : 0;
  const windowEnd = isVirtualized
    ? Math.min(totalSlots, clampedWindowStart + maxLive)
    : totalSlots;

  // Measure mounted slots (including inter-slot stride/margins) so off-window
  // spacers preserve real scroll heights.
  const [, setMeasuredVersion] = useState(0);
  useLayoutEffect(() => {
    if (!isVirtualized) return;
    const container = containerRef.current;
    if (!container) return;
    const heights = slotHeightsRef.current;
    const slotEls = [...container.querySelectorAll<HTMLElement>(":scope > .node-slot")];
    let changed = false;
    for (let i = 0; i < slotEls.length; i += 1) {
      const el = slotEls[i]!;
      const idx = Number(el.dataset.nodeIndex);
      if (!Number.isFinite(idx)) continue;
      const rect = el.getBoundingClientRect();
      const nextEl = slotEls[i + 1];
      let stride = rect.height || el.offsetHeight;
      if (nextEl && Number(nextEl.dataset.nodeIndex) === idx + 1) {
        const delta = nextEl.getBoundingClientRect().top - rect.top;
        if (delta > 0) stride = delta;
      } else if (stride > 0) {
        const style = getComputedStyle(el);
        const mt = Number.parseFloat(style.marginTop) || 0;
        const mb = Number.parseFloat(style.marginBottom) || 0;
        stride += mt + mb;
      }
      if (stride > 0 && Math.abs((heights.get(idx) ?? 0) - stride) > 0.5) {
        heights.set(idx, stride);
        changed = true;
      }
    }
    if (changed) setMeasuredVersion((v) => v + 1);
  }, [isVirtualized, clampedWindowStart, windowEnd, totalSlots]);

  const estimatedSlotHeight = (() => {
    const heights = slotHeightsRef.current;
    if (heights.size === 0) return defaultSlotHeight;
    let sum = 0;
    for (const value of heights.values()) sum += value;
    return sum / heights.size;
  })();

  // Update the live window when the nearest scrollable ancestor (or window) scrolls.
  useEffect(() => {
    if (!isVirtualized) return;
    const container = containerRef.current;
    if (!container) return;

    const findScrollParent = (node: HTMLElement | null): HTMLElement | Window => {
      let cur = node?.parentElement ?? null;
      while (cur) {
        const style = getComputedStyle(cur);
        if (/(auto|scroll|overlay)/.test(style.overflowY)) return cur;
        cur = cur.parentElement;
      }
      return window;
    };

    const scrollTarget = findScrollParent(container);
    const updateWindow = () => {
      const heights = slotHeightsRef.current;
      const fallback =
        heights.size > 0
          ? [...heights.values()].reduce((a, b) => a + b, 0) / heights.size
          : defaultSlotHeight;
      const maxStart = Math.max(0, totalSlots - maxLive);
      const rect = container.getBoundingClientRect();
      const hasLayout = rect.height > 0 || rect.top !== 0;

      let viewTop = 0;
      let viewHeight = 600;
      let atBottom = false;
      if (scrollTarget instanceof HTMLElement) {
        const scrollRect = scrollTarget.getBoundingClientRect();
        viewHeight = scrollTarget.clientHeight || scrollRect.height || 600;
        viewTop = hasLayout ? scrollRect.top - rect.top : scrollTarget.scrollTop;
        const maxScroll = Math.max(
          0,
          scrollTarget.scrollHeight - scrollTarget.clientHeight
        );
        if (maxScroll > 0 && scrollTarget.scrollTop >= maxScroll - 1) {
          atBottom = true;
        }
      } else {
        viewHeight = window.innerHeight || 600;
        viewTop = hasLayout ? -rect.top : window.scrollY;
        const doc = document.documentElement;
        const maxScroll = Math.max(0, doc.scrollHeight - window.innerHeight);
        if (maxScroll > 0 && window.scrollY >= maxScroll - 1) {
          atBottom = true;
        }
      }

      if (viewTop <= 1) {
        setWindowStart((prev) => (prev === 0 ? prev : 0));
        return;
      }
      if (atBottom) {
        setWindowStart((prev) => (prev === maxStart ? prev : maxStart));
        return;
      }

      const clampedTop = Math.max(0, viewTop);
      const viewBottom = clampedTop + viewHeight;
      let acc = 0;
      let firstVisible = 0;
      let foundFirst = false;
      let lastVisible = 0;
      for (let i = 0; i < totalSlots; i += 1) {
        const h = heights.get(i) ?? fallback;
        const slotTop = acc;
        const slotBottom = acc + h;
        if (!foundFirst && slotBottom > clampedTop) {
          firstVisible = i;
          foundFirst = true;
        }
        if (slotTop < viewBottom) {
          lastVisible = i;
        }
        acc = slotBottom;
      }
      if (!foundFirst) {
        firstVisible = totalSlots - 1;
        lastVisible = totalSlots - 1;
      }

      const center = Math.floor((firstVisible + lastVisible) / 2);
      const half = Math.floor(maxLive / 2);
      const nextStart = Math.max(0, Math.min(maxStart, center - half));
      setWindowStart((prev) => (prev === nextStart ? prev : nextStart));
    };

    const initialScrollTop =
      scrollTarget instanceof HTMLElement ? scrollTarget.scrollTop : window.scrollY;
    if (initialScrollTop > 1) updateWindow();
    scrollTarget.addEventListener("scroll", updateWindow, { passive: true });
    window.addEventListener("resize", updateWindow, { passive: true });
    return () => {
      scrollTarget.removeEventListener("scroll", updateWindow);
      window.removeEventListener("resize", updateWindow);
    };
  }, [isVirtualized, maxLive, totalSlots]);

  let topSpacerHeight = 0;
  let bottomSpacerHeight = 0;
  if (isVirtualized) {
    const heights = slotHeightsRef.current;
    for (let i = 0; i < clampedWindowStart; i += 1) {
      topSpacerHeight += heights.get(i) ?? estimatedSlotHeight;
    }
    for (let i = windowEnd; i < totalSlots; i += 1) {
      bottomSpacerHeight += heights.get(i) ?? estimatedSlotHeight;
    }
  }

  const initialBudget =
    props.initialRenderBatchSize !== undefined
      ? Math.max(0, Math.trunc(props.initialRenderBatchSize))
      : sourceMode === "content"
        ? Number.MAX_SAFE_INTEGER
        : 40;
  const batchEnabled =
    props.batchRendering !== false &&
    (props.renderBatchSize ?? 80) > 0 &&
    (sourceMode === "nodes" || initialBudget === 0);
  const batchStep =
    sourceMode === "content"
      ? Number.MAX_SAFE_INTEGER
      : Math.max(1, Math.trunc(props.renderBatchSize ?? 80));

  const [renderedCount, setRenderedCount] = useState(() =>
    batchEnabled ? initialBudget : Number.MAX_SAFE_INTEGER
  );

  const visibleLimit = batchEnabled ? Math.min(totalSlots, renderedCount) : totalSlots;

  useEffect(() => {
    if (!batchEnabled || renderedCount >= totalSlots) return;
    return uiClock.frame(() => {
      setRenderedCount((prev) =>
        sourceMode === "content" ? totalSlots : Math.min(totalSlots, prev + batchStep)
      );
    });
  }, [batchEnabled, batchStep, renderedCount, sourceMode, totalSlots]);

  const showCursor = Boolean(props.typewriter && !props.final);

  const { onMouseOver, onMouseOut } = props;

  const handleMouseOver = useCallback(
    (event: MouseEvent<HTMLDivElement>) => {
      if (!onMouseOver) return;
      const target = event.target as HTMLElement | null;
      if (!target?.closest(".node-content")) return;
      onMouseOver(event);
    },
    [onMouseOver]
  );

  const handleMouseOut = useCallback(
    (event: MouseEvent<HTMLDivElement>) => {
      if (!onMouseOut) return;
      const target = event.target as HTMLElement | null;
      if (!target?.closest(".node-content")) return;
      onMouseOut(event);
    },
    [onMouseOut]
  );

  const renderRoot = (index: number) => {
    const node = nodes[index]!;
    const rendered = renderNode(
      node,
      `${documentKey}-${index}`,
      index >= liveRootStart ? liveContext : context
    );
    return (
      <>
        {wrapRoot ? wrapRoot(rendered, index) : rendered}
        {showCursor && index === nodes.length - 1 && index >= liveRootStart ? (
          <LiveCursor />
        ) : null}
      </>
    );
  };

  const renderSlotContent = (slot: MarkdownPresentationSlot, slotIndex: number) => {
    if (slot.kind && slot.kind !== "comma-inline") {
      return (
        <div
          className="markdown-stream-bubble"
          data-kind={slot.kind}
          data-last-slot={slotIndex === slots.length - 1 || undefined}
        >
          {slot.rootIndices.map((index) => (
            <div
              className="markdown-stream-bubble-block"
              data-node-type={nodes[index]!.type}
              key={`${documentKey}-${index}`}
            >
              {renderRoot(index)}
            </div>
          ))}
        </div>
      );
    }
    return renderRoot(slot.rootIndices[0]!);
  };

  const visibleSlots = slots.slice(clampedWindowStart, windowEnd);

  return (
    <div
      ref={containerRef}
      className={isVirtualized ? "markdown-renderer virtualized" : "markdown-renderer"}
      data-custom-id={props.customId}
      onFocus={onMouseOver ? () => undefined : undefined}
      onBlur={onMouseOut ? () => undefined : undefined}
      onMouseOver={onMouseOver ? handleMouseOver : undefined}
      onMouseOut={onMouseOut ? handleMouseOut : undefined}
    >
      {isVirtualized ? (
        <div
          className="node-spacer"
          aria-hidden="true"
          style={{ height: `${topSpacerHeight}px` }}
        />
      ) : null}
      {visibleSlots.map((slot, offset) => {
        const slotIndex = clampedWindowStart + offset;
        const firstNode = nodes[slot.rootIndices[0]!]!;
        const nodeType = slot.kind ? "comma_document_bubble" : firstNode.type;
        const isMounted = slotIndex < visibleLimit;
        return (
          <div
            key={`${documentKey}-slot-${slotIndex}`}
            className="node-slot"
            data-node-index={slotIndex}
            data-node-type={nodeType}
          >
            {isMounted ? (
              <div className="node-content">{renderSlotContent(slot, slotIndex)}</div>
            ) : (
              <div
                className="node-placeholder"
                aria-hidden="true"
                style={{
                  minHeight: `${slotHeightsRef.current.get(slotIndex) ?? defaultSlotHeight}px`,
                }}
              />
            )}
          </div>
        );
      })}
      {isVirtualized ? (
        <div
          className="node-spacer"
          aria-hidden="true"
          style={{ height: `${bottomSpacerHeight}px` }}
        />
      ) : null}
    </div>
  );
}

function LiveCursor() {
  const cursorRef = useRef<HTMLSpanElement>(null);
  useLayoutEffect(() => {
    const cursor = cursorRef.current;
    const root = cursor?.closest<HTMLElement>(".node-content");
    const container = cursor?.closest<HTMLElement>(".markdown-renderer");
    if (!cursor || !root || !container) return;
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
      acceptNode(node) {
        const parent = node.parentElement;
        if (
          !node.textContent?.trim() ||
          !parent ||
          parent.closest(
            "pre, code, figure, table, svg, .katex, .math-block, .math-inline, script, style, [aria-hidden='true']"
          )
        ) {
          return NodeFilter.FILTER_REJECT;
        }
        return NodeFilter.FILTER_ACCEPT;
      },
    });
    let lastText: Node | null = null;
    let next: Node | null;
    while ((next = walker.nextNode())) lastText = next;
    if (!lastText?.textContent) {
      cursor.style.visibility = "hidden";
      return;
    }
    const range = document.createRange();
    const end = lastText.textContent.trimEnd().length;
    range.setStart(lastText, Math.max(0, end - 1));
    range.setEnd(lastText, end);
    const rects = range.getClientRects?.();
    const rect = rects?.[rects.length - 1];
    if (!rect) {
      cursor.style.visibility = "hidden";
      return;
    }
    const origin = container.getBoundingClientRect();
    cursor.style.visibility = "visible";
    cursor.style.transform = `translate(${rect.right - origin.left}px, ${rect.top - origin.top}px)`;
    cursor.style.height = `${rect.height}px`;
  });
  return <span aria-hidden="true" className="typewriter-cursor" ref={cursorRef} />;
}
