import {
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
  type RefObject,
} from "react";
import { Button } from "../Button";
import { FilePaperIcon } from "../file-type-icon/FilePaperIcon";
import { ArrowUpIcon, XIcon } from "../icons";
import { SettingsControlView } from "../settings-panel/SettingsPanel";
import { cx } from "../utils";
import { fieldMasks } from "./proactiveFileCardField";

export type ProactiveFileCardPreviewKind = "file" | "image";

/** The sample message box on screen, in points from the top-left of the main display. */
export interface ProactiveFileCardPreviewAnchor {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface ProactiveFileCardPreviewLabels {
  /** Names the File / Image switch. */
  kind: string;
  file: string;
  image: string;
  /** The suggestion's action, as on the desktop. */
  attach: string;
  /** Shows the same suggestion once on the desktop. */
  tryOnDesktop: string;
  /** A sample file and why it is offered, as Main words it. */
  fileName: string;
  fileReason: string;
  /** A sample screenshot and why it is offered, as Main words it. */
  imageName: string;
  imageReason: string;
  /** What the other person asked, in the sample conversation. */
  fileAsk: string;
  imageAsk: string;
  /** The reader's reply, sent before the draft. */
  reply: string;
  /** What the other person says to that, the last message before the draft. */
  followUp: string;
  /** What the reader is typing in the sample message box. */
  fileDraft: string;
  imageDraft: string;
}

export interface ProactiveFileCardPreviewProps {
  labels: ProactiveFileCardPreviewLabels;
  /** Suggestions are off: the suggestion waits, quieter, so the reader sees what turning them on brings. */
  inactive?: boolean;
  defaultKind?: ProactiveFileCardPreviewKind;
  /**
   * Shows the suggestion on the desktop once, over this preview's message box
   * (`anchor`); absent where it cannot (the web app).
   */
  onTryOnDesktop?: (
    kind: ProactiveFileCardPreviewKind,
    anchor?: ProactiveFileCardPreviewAnchor
  ) => void;
  className?: string;
}

const isBreak = (character: string) => /[\s._-]/.test(character);

/** The lengths of a text's words, between its breaks. */
const runs = (text: string) =>
  text.split(/[\s._-]/u).map((run) => Array.from(run).length);

/**
 * A name shortened in its middle as the desktop suggestion shortens it
 * (MiddleTruncation in ProactiveFileCardHost): its start and its end with
 * "…" between, the type whole, cut between words where one fits, else between
 * letters; either way no lone letter is left beside the "…" where another cut
 * fits.
 */
export const fitFileName = (
  name: string,
  width: number,
  measure: (text: string) => number
) => {
  if (measure(name) <= width) return name;
  const dot = name.lastIndexOf(".");
  const stemEnd = dot > 0 && name.length - dot <= 9 ? dot : name.length;
  // By code point, so a character is never split.
  const stem = Array.from(name.slice(0, stemEnd));
  const type = name.slice(stemEnd);
  const shown = (head: number, tail: number) =>
    stem
      .slice(0, head)
      .join("")
      .replace(/[\s._-]+$/u, "") +
    "…" +
    stem
      .slice(stem.length - tail)
      .join("")
      .replace(/^[\s._-]+/u, "") +
    type;
  const best = (
    heads: number[],
    tails: number[],
    allowed = (_head: number, _tail: number) => true
  ) => {
    let found: [number, number] | undefined;
    for (const head of heads) {
      for (const tail of tails) {
        if (head + tail >= stem.length || !allowed(head, tail)) continue;
        if (measure(shown(head, tail)) > width) continue;
        if (
          !found ||
          head + tail > found[0] + found[1] ||
          (head + tail === found[0] + found[1] && tail > found[1])
        ) {
          found = [head, tail];
        }
      }
    }
    return found;
  };
  const breaks = stem.flatMap((character, index) =>
    isBreak(character) ? [index] : []
  );
  const words = best(
    breaks.map((index) => index + 1).filter((head) => head < stem.length),
    breaks.map((index) => stem.length - index - 1).filter((tail) => tail > 0)
  );
  if (words) return shown(...words);
  // No break fits: cut between letters, and where it can, with no lone letter
  // by the "…" ("S…t 14.32.png").
  const leavesLoneLetter = (head: number, tail: number) => {
    const [start, end] = shown(head, tail)
      .slice(0, -type.length || undefined)
      .split("…");
    return runs(start ?? "").at(-1) === 1 || runs(end ?? "")[0] === 1;
  };
  const letters = stem.map((_, index) => index).filter((count) => count > 0);
  const cut =
    best(letters, letters, (head, tail) => !leavesLoneLetter(head, tail)) ??
    best(letters, letters);
  return cut ? shown(...cut) : `…${type}`;
};

/**
 * Where it cannot be measured (no canvas), the name shortens with CSS: the
 * start gives way first, its last word and its type stay.
 */
const FileName = ({ name }: { name: string }) => {
  const dot = name.lastIndexOf(".");
  const stemEnd = dot > 0 ? dot : name.length;
  const lastBreak = Math.max(
    ...[" ", "-", "_"].map((separator) => name.lastIndexOf(separator, stemEnd - 1))
  );
  const cut = lastBreak > 0 ? lastBreak + 1 : Math.max(0, stemEnd - 7);
  return (
    <span className="comma-proactive-preview__name">
      <span className="comma-proactive-preview__stem">{name.slice(0, cut)}</span>
      <span className="comma-proactive-preview__extension">{name.slice(cut)}</span>
    </span>
  );
};

/** Two versions of one line in the same place; the shown one follows the preview's kind. */
const Swap = ({
  className,
  file,
  image,
}: {
  className: string;
  file: ReactNode;
  image: ReactNode;
}) => (
  <span className={cx("comma-proactive-preview__swap", className)}>
    <span className="comma-proactive-preview__variant" data-kind="file">
      {file}
    </span>
    <span className="comma-proactive-preview__variant" data-kind="image">
      {image}
    </span>
  </span>
);

/**
 * A screenshot as the thumbnail shows it: a dark list of tasks, small enough
 * that only its shape reads, as a real capture's does at this size.
 */
const SampleScreenshot = () => (
  <span className="comma-proactive-preview__shot">
    <span className="comma-proactive-preview__shot-rail" />
    <span className="comma-proactive-preview__shot-list">
      <span className="comma-proactive-preview__shot-title" />
      {(["progress", "progress", "done", "done", "waiting"] as const).map(
        (state, index) => (
          <span
            className="comma-proactive-preview__shot-row"
            data-selected={index === 1 ? "true" : undefined}
            key={index}
          >
            <span className="comma-proactive-preview__shot-dot" data-state={state} />
            <span className="comma-proactive-preview__shot-text" data-row={index} />
          </span>
        )
      )}
    </span>
  </span>
);

/** Room the measured widths leave for rounding, so a name never loses its last pixel. */
const SLACK = 1;

/**
 * The suggestion's width and its name as the desktop works them out
 * (CardMetrics): as wide as the whole name, the reason and the action need,
 * within 200-288pt and the message box, the name otherwise shortened in its
 * middle and the width then narrowed to what it leaves. The words are
 * measured as the page draws them (the probes), the action as laid out.
 * Undefined where nothing is laid out: CSS shortens the name then.
 */
function useDesktopFit(
  root: RefObject<HTMLSpanElement | null>,
  kind: ProactiveFileCardPreviewKind,
  name: string,
  reason: string,
  attach: string
) {
  const [fit, setFit] = useState<{ width: number; name: string }>();
  useLayoutEffect(() => {
    const element = root.current;
    const scene = element?.closest<HTMLElement>(".comma-proactive-preview__scene");
    const composer = scene?.querySelector<HTMLElement>(
      ".comma-proactive-preview__composer"
    );
    const [titleProbe, reasonProbe] = Array.from(
      element?.querySelectorAll<HTMLElement>(".comma-proactive-preview__probe") ?? []
    );
    const action = element?.querySelector<HTMLElement>(
      ".comma-proactive-preview__action"
    );
    if (!scene || !composer || !titleProbe || !reasonProbe || !action) return;
    const measure = (probe: HTMLElement, text: string) => {
      probe.textContent = text;
      return probe.offsetWidth;
    };
    const update = () => {
      const titleWidth = (text: string) => measure(titleProbe, text);
      const whole = titleWidth(name);
      if (whole === 0) return;
      const why = measure(reasonProbe, reason);
      // The file, the gaps, the action, the × and the slack: all but the words.
      const fixed =
        (kind === "file" ? 28 : 36) + 10 + 10 + action.offsetWidth + 6 + 18 + SLACK;
      const limit = Math.min(288, composer.offsetWidth);
      const shown =
        fixed + Math.max(whole, why) <= limit
          ? name
          : fitFileName(name, limit - fixed, titleWidth);
      const natural = Math.ceil(fixed + Math.max(titleWidth(shown), why));
      const width = Math.min(Math.max(natural, Math.min(200, limit)), limit);
      setFit((last) =>
        last?.width === width && last.name === shown ? last : { width, name: shown }
      );
    };
    update();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(update);
    observer.observe(composer);
    return () => observer.disconnect();
  }, [root, kind, name, reason, attach]);
  return fit;
}

/**
 * One suggestion as the desktop draws it: no card, only the file, its name
 * and why it is offered, the action and the ×, over a field of blur that
 * fades out into what is behind under a faint grey mist
 * (proactiveFileCardField), with a lift under the words that keeps them
 * readable.
 */
const Suggestion = ({
  kind,
  name,
  reason,
  attach,
}: {
  kind: ProactiveFileCardPreviewKind;
  name: string;
  reason: string;
  attach: string;
}) => {
  const root = useRef<HTMLSpanElement>(null);
  const fit = useDesktopFit(root, kind, name, reason, attach);
  const width = fit?.width;
  const masks = useMemo(
    () => (width ? fieldMasks(width, (kind === "file" ? 28 : 36) + 10) : undefined),
    [width, kind]
  );
  return (
    <span
      className="comma-proactive-preview__suggestion"
      data-card={kind}
      ref={root}
      style={width ? { width } : undefined}
    >
      {masks ? (
        <span className="comma-proactive-preview__field">
          {masks.blur.map((layer) => (
            <span
              className="comma-proactive-preview__layer comma-proactive-preview__blur"
              key={layer.radius}
              style={{
                WebkitBackdropFilter: `blur(${layer.radius}px)`,
                backdropFilter: `blur(${layer.radius}px)`,
                WebkitMaskImage: `url(${layer.mask})`,
                maskImage: `url(${layer.mask})`,
              }}
            />
          ))}
          <span
            className="comma-proactive-preview__layer comma-proactive-preview__tint"
            style={{
              WebkitMaskImage: `url(${masks.tint})`,
              maskImage: `url(${masks.tint})`,
            }}
          />
          <span
            className="comma-proactive-preview__layer comma-proactive-preview__halo"
            style={{
              WebkitMaskImage: `url(${masks.halo})`,
              maskImage: `url(${masks.halo})`,
            }}
          />
        </span>
      ) : null}
      <span className="comma-proactive-preview__layer comma-proactive-preview__plate" />
      <span className="comma-proactive-preview__content">
        {kind === "file" ? (
          <span className="comma-proactive-preview__paper">
            <FilePaperIcon fileName={name} />
          </span>
        ) : (
          <span className="comma-proactive-preview__thumbnail">
            <SampleScreenshot />
          </span>
        )}
        <span className="comma-proactive-preview__text">
          <span className="comma-proactive-preview__title">
            {fit ? (
              <span className="comma-proactive-preview__name">{fit.name}</span>
            ) : (
              <FileName name={name} />
            )}
            <span className="comma-proactive-preview__probe" />
          </span>
          <span className="comma-proactive-preview__reason">
            {reason}
            <span className="comma-proactive-preview__probe" />
          </span>
        </span>
        <span className="comma-proactive-preview__action">{attach}</span>
        <span className="comma-proactive-preview__dismiss">
          <XIcon className="comma-proactive-preview__dismiss-icon" />
        </span>
      </span>
    </span>
  );
};

/**
 * Where an element is on screen, in points from the top-left of the main
 * display, for Main to place the desktop suggestion over it. The page may be
 * zoomed (its CSS pixels then differ from the window's points) and the
 * window may have a title bar above the page; it has no side frame.
 */
const screenRect = (element: Element): ProactiveFileCardPreviewAnchor => {
  const rect = element.getBoundingClientRect();
  const zoom = window.innerWidth > 0 ? window.outerWidth / window.innerWidth : 1;
  const chrome = Math.max(0, window.outerHeight - window.innerHeight * zoom);
  return {
    x: Math.round(window.screenX + rect.left * zoom),
    y: Math.round(window.screenY + chrome + rect.top * zoom),
    width: Math.round(rect.width * zoom),
    height: Math.round(rect.height * zoom),
  };
};

/**
 * Settings › Proactive suggestions: the desktop suggestion that offers a file
 * beside the message box being typed in, at its real size and on the box's
 * top-right corner, over a conversation, with a switch between a document and
 * a screenshot. The question it answers stays clear of the field; the two
 * short messages after it are what the blur passes over.
 */
export const ProactiveFileCardPreview = ({
  labels,
  inactive = false,
  defaultKind = "file",
  onTryOnDesktop,
  className,
}: ProactiveFileCardPreviewProps) => {
  const [kind, setKind] = useState<ProactiveFileCardPreviewKind>(defaultKind);
  const composer = useRef<HTMLDivElement>(null);
  return (
    <div
      className={cx("comma-proactive-preview", className)}
      data-inactive={inactive ? "true" : undefined}
      data-kind={kind}
      data-slot="proactive-file-card-preview"
    >
      <div aria-hidden="true" className="comma-proactive-preview__stage">
        <div className="comma-proactive-preview__scene">
          <div className="comma-proactive-preview__thread">
            <Swap
              className="comma-proactive-preview__ask"
              file={labels.fileAsk}
              image={labels.imageAsk}
            />
            <span className="comma-proactive-preview__bubble comma-proactive-preview__reply">
              {labels.reply}
            </span>
            <span className="comma-proactive-preview__bubble comma-proactive-preview__follow-up">
              {labels.followUp}
            </span>
          </div>
          <div className="comma-proactive-preview__composer" ref={composer}>
            <Swap
              className="comma-proactive-preview__draft"
              file={
                <>
                  {labels.fileDraft}
                  <span className="comma-proactive-preview__caret" />
                </>
              }
              image={
                <>
                  {labels.imageDraft}
                  <span className="comma-proactive-preview__caret" />
                </>
              }
            />
            <span className="comma-proactive-preview__send">
              <ArrowUpIcon className="comma-proactive-preview__send-icon" />
            </span>
          </div>
          <Suggestion
            attach={labels.attach}
            kind="file"
            name={labels.fileName}
            reason={labels.fileReason}
          />
          <Suggestion
            attach={labels.attach}
            kind="image"
            name={labels.imageName}
            reason={labels.imageReason}
          />
        </div>
      </div>
      <div className="comma-proactive-preview__controls">
        <SettingsControlView
          control={{
            type: "segmented",
            items: [
              { id: "file", label: labels.file },
              { id: "image", label: labels.image },
            ],
            value: kind,
            onChange: (id) => setKind(id === "image" ? "image" : "file"),
          }}
          label={labels.kind}
        />
        {onTryOnDesktop ? (
          <Button
            hierarchy="secondary-gray"
            onPress={() =>
              onTryOnDesktop(
                kind,
                composer.current ? screenRect(composer.current) : undefined
              )
            }
            size="medium"
          >
            {labels.tryOnDesktop}
          </Button>
        ) : null}
      </div>
    </div>
  );
};
