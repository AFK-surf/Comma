import { useCommaMessages } from "@comma/i18n/react";
import { ArrowRightIcon, PlusIcon } from "@comma/ui/components/icons";
import { MarkdownStream } from "@comma/ui/components/markdown-stream";
import { useLayoutEffect, useRef, useState } from "react";
import { parseFieldDiffLines, type HomeReviewFieldDiff } from "./homeReviewModels";
import { isPlainProse, readHomeProse, type HomeProseBlock } from "./homeReviewProse";

/** A summary with at least this many `Field: old -> new` lines reads as a diff table. */
const FIELD_DIFF_MIN_ROWS = 2;
const FIELD_DIFF_MAX_ROWS = 5;
/** Without layout (no measured box) a summary past these bounds starts folded. */
const FOLDED_CHARS = 280;
const FOLDED_LINES = 7;

/** The `Field  old -> new` rows a card shows for proposed changes. */
export function HomeFieldDiffTable({
  fields,
}: {
  fields: readonly HomeReviewFieldDiff[];
}) {
  return (
    <dl className="comma-fp-diff-table">
      {fields.map((change) => (
        <div className="comma-fp-diff-row" key={change.field}>
          <dt className="comma-fp-diff-label">{change.field}</dt>
          <dd className="comma-fp-diff-value">
            <span className="comma-fp-diff-from">{change.from}</span>
            <ArrowRightIcon aria-hidden className="comma-fp-diff-arrow" />
            <span className="comma-fp-diff-to">{change.to}</span>
          </dd>
        </div>
      ))}
    </dl>
  );
}

function ProseBlock({ block }: { block: HomeProseBlock }) {
  switch (block.kind) {
    case "heading":
      return <p className="comma-fp-prose-heading">{block.text}</p>;
    case "meta":
      return (
        <dl className="comma-fp-prose-meta">
          {block.rows.map((row, index) => (
            <div className="comma-fp-prose-meta-row" key={`${row.key}-${index}`}>
              <dt>{row.key}</dt>
              <dd>{row.value}</dd>
            </div>
          ))}
        </dl>
      );
    case "list": {
      const List = block.ordered ? "ol" : "ul";
      return (
        <List className="comma-fp-prose-list">
          {block.items.map((item, index) => (
            <li key={index}>{item}</li>
          ))}
        </List>
      );
    }
    case "divider":
      return <hr className="comma-fp-prose-divider" />;
    case "paragraph":
      return (
        <p className="comma-fp-prose-paragraph">
          {block.label ? (
            <span className="comma-fp-prose-label">
              {block.label}
              {/[\p{Script=Han}]$/u.test(block.label) ? "：" : ": "}
            </span>
          ) : null}
          {block.text}
        </p>
      );
  }
}

/**
 * A card's plain-text excerpt (an email's preview, a source's quote) with the
 * structure its lines already have: a subject, short `Key: value` facts,
 * labelled paragraphs, lists, and a quieter footer below a divider
 * (homeReviewProse). One plain paragraph stays one paragraph.
 */
export function HomeReviewProse({
  clamped,
  plainClassName = "comma-fp-card-prose",
  text,
}: {
  /** Folded to its first lines, fading out at the fold. */
  clamped?: boolean | undefined;
  /** The paragraph's class when the text is one plain paragraph. */
  plainClassName?: string | undefined;
  text: string;
}) {
  const prose = readHomeProse(text);
  if (isPlainProse(prose)) {
    return (
      <p className={plainClassName} data-clamped={clamped ? "true" : undefined}>
        {text.trim()}
      </p>
    );
  }
  return (
    <div className="comma-fp-prose" data-clamped={clamped ? "true" : undefined}>
      {prose.blocks.map((block, index) => (
        <ProseBlock block={block} key={index} />
      ))}
      {prose.footnote.length > 0 ? (
        <>
          <hr className="comma-fp-prose-divider" />
          <div className="comma-fp-prose-footnote">
            {prose.footnote.map((block, index) => (
              <ProseBlock block={block} key={index} />
            ))}
          </div>
        </>
      ) : null}
    </div>
  );
}

function looksLong(text: string): boolean {
  return (
    text.length > FOLDED_CHARS ||
    text.split("\n").filter((line) => line.trim()).length > FOLDED_LINES
  );
}

/**
 * A Worker's written result as Markdown, folded to a few lines with a
 * `Show more` / `Show less` toggle when it runs longer. Where the browser lays
 * it out, the fold is measured; elsewhere its length decides.
 */
export function HomeReviewMarkdown({
  testId,
  text,
}: {
  testId?: string | undefined;
  text: string;
}) {
  const messages = useCommaMessages();
  const [expanded, setExpanded] = useState(false);
  const [overflows, setOverflows] = useState<boolean | undefined>(undefined);
  const clipRef = useRef<HTMLDivElement | null>(null);

  useLayoutEffect(() => {
    const node = clipRef.current;
    if (!node || expanded) return undefined;
    const measure = () => {
      // No layout (jsdom, a hidden rail): leave it to the text's length.
      if (node.clientHeight === 0) return;
      setOverflows(node.scrollHeight > node.clientHeight + 1);
    };
    measure();
    if (typeof ResizeObserver === "undefined") return undefined;
    // The box stops growing at the fold; its content keeps telling.
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    if (node.firstElementChild) observer.observe(node.firstElementChild);
    return () => observer.disconnect();
  }, [expanded, text]);

  const foldable = overflows ?? looksLong(text);
  return (
    <div className="comma-fp-card-summary" data-testid={testId}>
      <div
        className="comma-fp-card-markdown"
        data-clamped={!expanded && foldable ? "true" : undefined}
        data-folded={expanded ? undefined : "true"}
        ref={clipRef}
      >
        <MarkdownStream content={text} final showCodeBlockHeader={false} />
      </div>
      {foldable || expanded ? (
        <button
          aria-expanded={expanded}
          className="comma-fp-expand-prose-btn"
          onClick={() => setExpanded((current) => !current)}
          type="button"
        >
          {expanded
            ? messages.home_review_show_less()
            : messages.home_review_show_more()}
        </button>
      ) : null}
    </div>
  );
}

/**
 * A Worker's written result inside a decision card: proposed field changes as
 * the struck-through diff table, anything else as folded Markdown.
 */
export function HomeReviewResult({
  testId,
  text,
}: {
  testId?: string | undefined;
  text: string;
}) {
  const diffs = parseFieldDiffLines(text);
  if (diffs.length >= FIELD_DIFF_MIN_ROWS) {
    // The lines around the changes (a lead, a note) stay as written above them.
    const note = text
      .split("\n")
      .filter((line) => parseFieldDiffLines(line).length === 0)
      .join("\n")
      .replace(/\n{3,}/g, "\n\n")
      .trim();
    return (
      <div className="comma-fp-card-section comma-fp-card-result" data-testid={testId}>
        {note ? (
          <div className="comma-fp-card-markdown comma-fp-card-result-note">
            <MarkdownStream content={note} final showCodeBlockHeader={false} />
          </div>
        ) : null}
        <HomeFieldDiffTable fields={diffs.slice(0, FIELD_DIFF_MAX_ROWS)} />
      </div>
    );
  }
  return (
    <div className="comma-fp-card-body-section comma-fp-card-result">
      <HomeReviewMarkdown testId={testId} text={text} />
    </div>
  );
}

function fitToContent(input: HTMLTextAreaElement) {
  // `field-sizing: content` grows the box where the browser has it.
  if (typeof CSS !== "undefined" && CSS.supports?.("field-sizing", "content")) return;
  input.style.height = "auto";
  input.style.height = `${input.scrollHeight}px`;
}

/**
 * Text a card proposes (a reply, a comment), as plain text the reader edits
 * where it stands: at rest it reads as the card's body, a click puts the caret
 * where it lands, and Escape leaves the field. An empty comment waits as a
 * quiet "Add a note". Putting back the card's text is the card's own action
 * (its Reset beside the main button).
 */
export function HomeEditableDraft({
  label,
  onChange,
  placeholder,
  testId,
  value,
}: {
  /** Names the field for assistive tech. */
  label: string;
  onChange: (value: string) => void;
  /** Shown, as a quiet add button, when there is no text yet. */
  placeholder?: string | undefined;
  testId?: string | undefined;
  value: string;
}) {
  const messages = useCommaMessages();
  const [adding, setAdding] = useState(false);
  const inputRef = useRef<HTMLTextAreaElement | null>(null);

  useLayoutEffect(() => {
    const input = inputRef.current;
    if (input) fitToContent(input);
  }, [value]);

  useLayoutEffect(() => {
    if (adding) inputRef.current?.focus();
  }, [adding]);

  if (!value.trim() && !adding) {
    return (
      <button
        className="comma-fp-editable-add"
        onClick={() => setAdding(true)}
        type="button"
      >
        <PlusIcon aria-hidden />
        <span>{placeholder ?? messages.home_review_add_note()}</span>
      </button>
    );
  }

  return (
    <textarea
      aria-label={label}
      className="comma-fp-editable"
      data-testid={testId}
      onBlur={() => setAdding(false)}
      onChange={(event) => onChange(event.target.value)}
      onKeyDown={(event) => {
        if (event.key !== "Escape") return;
        // Escape leaves the field; the surface around it (a queue) stays.
        event.preventDefault();
        event.stopPropagation();
        event.currentTarget.blur();
      }}
      ref={inputRef}
      rows={1}
      value={value}
    />
  );
}
