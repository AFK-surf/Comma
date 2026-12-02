import { type HTMLAttributes, type Key, useEffect, useRef, useState } from "react";
import { cx } from "../utils";
import { afterAnimations, motionDuration } from "../../tokens/motion";

// Settles the swap where the Web Animations API is missing (tests, old engines):
// the new title's stagger plus its arrival, which outlasts the old one's exit.
const titleSwapFallbackMs =
  motionDuration.revealStagger + motionDuration.stateSwapEnter;

// Titles still fading out at once. A rename that lands while one is leaving
// lets it finish rather than cutting it; beyond this the oldest goes at once.
const maxLeaving = 2;

export interface TitleSwapProps extends Omit<
  HTMLAttributes<HTMLSpanElement>,
  "children"
> {
  text: string;
  /**
   * What the title names, such as a Task id. A new title for the same thing
   * transitions in; a host reused for another thing shows its title at once.
   */
  identity?: Key | undefined;
  /** Classes the text itself needs, such as a line clamp. */
  textClassName?: string | undefined;
}

type Layer = { key: number; text: string };

type Swap = {
  identity: Key | undefined;
  current: Layer;
  /** Earlier titles still fading out, oldest first. */
  leaving: Layer[];
};

/**
 * A title that dynamically refines while it is on screen. The new text enters
 * where it will rest while the old one leaves over it, so the host sizes to the
 * new title at once and nothing around it is laid out twice. Only opacity and
 * transform move, and only during the swap.
 *
 * The motion is CSS transitions, not keyframes: a title that was arriving keeps
 * its element when the next rename sends it away, so it leaves from where it
 * stood instead of popping back to full ink. Global reduced-motion rules
 * collapse the transitions to an instant swap.
 */
export function TitleSwap({
  className,
  identity,
  text,
  textClassName,
  ...props
}: TitleSwapProps) {
  const [swap, setSwap] = useState<Swap>({
    identity,
    current: { key: 0, text },
    leaving: [],
  });
  if (swap.current.text !== text || swap.identity !== identity) {
    const renamed = swap.identity === identity && swap.current.text !== "";
    setSwap({
      identity,
      current: { key: swap.current.key + 1, text },
      leaving: renamed ? [...swap.leaving, swap.current].slice(-maxLeaving) : [],
    });
  }
  const swapping = swap.leaving.length > 0;
  const version = swap.current.key;
  const hostRef = useRef<HTMLSpanElement>(null);

  useEffect(() => {
    const host = hostRef.current;
    if (!swapping || !host) return undefined;
    return afterAnimations(host, titleSwapFallbackMs, () =>
      setSwap((current) =>
        current.current.key === version ? { ...current, leaving: [] } : current
      )
    );
  }, [version, swapping]);

  return (
    <span
      {...props}
      className={cx("comma-title-swap", className)}
      data-swapping={swapping ? "true" : undefined}
      ref={hostRef}
    >
      {/* One keyed list, so the arriving title's element is the one that
          leaves when the next rename lands. */}
      {[...swap.leaving, swap.current].map((layer) => {
        const leaving = layer !== swap.current;
        return (
          <span
            aria-hidden={leaving || undefined}
            className={cx("comma-title-swap-text", textClassName)}
            data-motion={leaving ? "exit" : swapping ? "enter" : undefined}
            key={layer.key}
          >
            {layer.text}
          </span>
        );
      })}
    </span>
  );
}
