import { documentNodes, type MarkdownNode } from "@comma/core/markdown";
import { useCommaMessages } from "@comma/i18n/react";
import { useMemo, type ReactNode } from "react";

/**
 * Only `https:` addresses open, and only when pressed, as Main's `openExternalSource`
 * allows; anything else stays text.
 */
export function openableUrl(href: unknown): string | undefined {
  if (typeof href !== "string") return undefined;
  try {
    const url = new URL(href);
    return url.protocol === "https:" ? url.href : undefined;
  } catch {
    return undefined;
  }
}

type RenderContext = {
  onOpenSource: (url: string) => void;
  blockedImage: (alt: string) => string;
};

const childrenOf = (node: MarkdownNode): readonly MarkdownNode[] =>
  Array.isArray(node.children) ? node.children : [];

const textOf = (node: MarkdownNode): string => {
  if (typeof node.content === "string") return node.content;
  if (typeof node.code === "string") return node.code;
  if (typeof node.text === "string" && !Array.isArray(node.children)) return node.text;
  return childrenOf(node).map(textOf).join("");
};

const cells = (row: MarkdownNode) =>
  (Array.isArray(row.cells) ? row.cells : []) as MarkdownNode[];

function renderAll(
  nodes: readonly MarkdownNode[],
  context: RenderContext
): ReactNode[] {
  return nodes.map((node, index) => renderNode(node, index, context));
}

/**
 * One node as React elements. Nothing here sets HTML or loads anything: raw HTML shows
 * as its text, an image is a placeholder that says in words what was blocked (no `<img>`,
 * so no request leaves this window), and a link is a button that hands its address to
 * `onOpenSource` when pressed, never before. Headings are words only: what a source left
 * unread is said by the source itself (`readStatus`), not guessed from a heading.
 */
function renderNode(
  node: MarkdownNode,
  key: number,
  context: RenderContext
): ReactNode {
  const children = () => renderAll(childrenOf(node), context);
  switch (node.type) {
    case "text":
      return typeof node.content === "string" ? node.content : "";
    case "paragraph":
      return (
        <p key={key} className="comma-draft-markdown__block comma-draft-markdown__p">
          {children()}
        </p>
      );
    case "heading": {
      const level = typeof node.level === "number" ? node.level : 2;
      const className = "comma-draft-markdown__block comma-draft-markdown__heading";
      const shownLevel = Math.min(level, 4);
      // The window's own title is the page's h1: the draft's headings sit under it.
      if (level <= 1)
        return (
          <h2 key={key} className={className} data-level={shownLevel}>
            {children()}
          </h2>
        );
      if (level === 2)
        return (
          <h3 key={key} className={className} data-level={shownLevel}>
            {children()}
          </h3>
        );
      return (
        <h4 key={key} className={className} data-level={shownLevel}>
          {children()}
        </h4>
      );
    }
    case "strong":
      return <strong key={key}>{children()}</strong>;
    case "emphasis":
      return <em key={key}>{children()}</em>;
    case "strikethrough":
      return <s key={key}>{children()}</s>;
    case "inline_code":
      return (
        <code key={key} className="comma-draft-markdown__code">
          {textOf(node)}
        </code>
      );
    case "code_block":
      return (
        <pre
          key={key}
          className="comma-draft-markdown__block comma-draft-markdown__pre"
        >
          <code>
            {typeof node.code === "string"
              ? node.code.replace(/\n$/, "")
              : textOf(node)}
          </code>
        </pre>
      );
    case "link": {
      const url = openableUrl(node.href);
      if (!url) return <span key={key}>{children()}</span>;
      return (
        <button
          key={key}
          type="button"
          className="comma-draft-markdown__link"
          title={url}
          onClick={() => context.onOpenSource(url)}
        >
          {children()}
        </button>
      );
    }
    case "image": {
      const alt = typeof node.alt === "string" ? node.alt.trim() : "";
      const label = context.blockedImage(alt);
      return (
        <span key={key} className="comma-draft-markdown__image" data-blocked-image="">
          {label}
        </span>
      );
    }
    case "list": {
      const items = (Array.isArray(node.items) ? node.items : []) as MarkdownNode[];
      const rendered = items.map((item, index) => (
        <li key={index} className="comma-draft-markdown__item">
          {renderAll(childrenOf(item), context)}
        </li>
      ));
      return node.ordered ? (
        <ol
          key={key}
          className="comma-draft-markdown__block comma-draft-markdown__list"
          data-ordered=""
          start={typeof node.start === "number" ? node.start : undefined}
        >
          {rendered}
        </ol>
      ) : (
        <ul
          key={key}
          className="comma-draft-markdown__block comma-draft-markdown__list"
        >
          {rendered}
        </ul>
      );
    }
    case "list_item":
      return (
        <li key={key} className="comma-draft-markdown__item">
          {children()}
        </li>
      );
    case "blockquote":
      return (
        <blockquote
          key={key}
          className="comma-draft-markdown__block comma-draft-markdown__quote"
        >
          {children()}
        </blockquote>
      );
    case "thematic_break":
      return (
        <hr
          key={key}
          className="comma-draft-markdown__block comma-draft-markdown__rule"
        />
      );
    case "hardbreak":
      return <br key={key} />;
    case "table": {
      const header = node.header as MarkdownNode | undefined;
      const rows = (Array.isArray(node.rows) ? node.rows : []) as MarkdownNode[];
      return (
        <div
          key={key}
          className="comma-draft-markdown__block comma-draft-markdown__table"
        >
          <table className="comma-draft-markdown__grid">
            {header ? (
              <thead>
                <tr>
                  {cells(header).map((cell, index) => (
                    <th
                      key={index}
                      className="comma-draft-markdown__cell"
                      data-header=""
                    >
                      {renderAll(childrenOf(cell), context)}
                    </th>
                  ))}
                </tr>
              </thead>
            ) : null}
            <tbody>
              {rows.map((row, rowIndex) => (
                <tr key={rowIndex}>
                  {cells(row).map((cell, index) => (
                    <td key={index} className="comma-draft-markdown__cell">
                      {renderAll(childrenOf(cell), context)}
                    </td>
                  ))}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      );
    }
    case "html_block":
      return (
        <p key={key} className="comma-draft-markdown__block comma-draft-markdown__p">
          {typeof node.content === "string" ? node.content : textOf(node)}
        </p>
      );
    case "html_inline":
      return typeof node.content === "string" ? node.content : textOf(node);
    case "math_inline":
    case "math_block":
      return (
        <code key={key} className="comma-draft-markdown__code">
          {textOf(node)}
        </code>
      );
    default:
      return Array.isArray(node.children) ? (
        <span key={key}>{children()}</span>
      ) : (
        textOf(node)
      );
  }
}

/**
 * A drafted PRD's Markdown, drawn with nothing that can reach the network
 * (REQ-R-03): parsed by the client core (`@comma/core/markdown`), rendered element by
 * element from a closed list of kinds.
 */
export function ProactiveDraftMarkdown({
  markdown,
  title,
  onOpenSource,
}: {
  markdown: string;
  /** The draft's title, shown above it: a first heading that repeats it is left out. */
  title?: string;
  onOpenSource: (url: string) => void;
}) {
  const m = useCommaMessages();
  const nodes = useMemo(() => {
    const parsed = documentNodes([{ type: "markdown", text: markdown }]);
    const [first, ...rest] = parsed;
    const repeatsTitle =
      first?.type === "heading" &&
      first.level === 1 &&
      title !== undefined &&
      textOf(first).trim() === title.trim();
    return repeatsTitle ? rest : parsed;
  }, [markdown, title]);
  const context: RenderContext = {
    onOpenSource,
    blockedImage: (alt) =>
      alt
        ? m.ui_proactive_draft_blocked_image_named({ alt })
        : m.ui_proactive_draft_blocked_image(),
  };
  return <div className="comma-draft-markdown">{renderAll(nodes, context)}</div>;
}
