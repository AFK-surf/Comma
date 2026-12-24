/**
 * Point to Ask is one surface from the pick to the close: the target's label
 * becomes the composer, the composer becomes the card, and the card goes back
 * to the label. What both ends of a turn show (the app logo, the words just
 * sent) travels. Only what one end shows fades.
 */

const EASE_DRAWER = "cubic-bezier(0.32, 0.72, 0, 1)";
const EASE_OUT = "cubic-bezier(0.23, 1, 0.32, 1)";
const PICK_MS = 270;
const EXPAND_MS = 280;
const GROW_MS = 220;

type Spec = [
  target: Element | null | undefined,
  frames: Keyframe[],
  timing: KeyframeAnimationOptions,
];
export type CancelMotion = () => void;

const rect = (el: Element) => el.getBoundingClientRect();
const move = (x: number, y: number, scale = 1) =>
  `translate(${x}px, ${y}px) scale(${scale})`;
const fadeIn = (
  duration: number,
  delay = 0
): [Keyframe[], KeyframeAnimationOptions] => [
  [{ opacity: 0 }, { opacity: 1 }],
  { duration, delay, easing: EASE_OUT },
];
const fadeOut = (
  duration: number,
  delay = 0
): [Keyframe[], KeyframeAnimationOptions] => [
  [{ opacity: 1 }, { opacity: 0 }],
  { duration, delay, easing: "linear" },
];

/** Plays every spec together. `done` runs once, when the last one ends or on cancel. */
function play(specs: Spec[], done?: () => void, ended?: () => void): CancelMotion {
  const running = new Set<Animation>();
  let active = true;
  const finish = () => {
    if (!active) return;
    active = false;
    for (const a of running) a.cancel();
    done?.();
  };
  // `ended` leaves every element as its last frame has it, for a caller that takes them away.
  let settled = false;
  const settle = () => {
    if (!active || settled) return;
    settled = true;
    (ended ?? finish)();
  };
  for (const [el, frames, timing] of specs) {
    if (!el) continue;
    const a = el.animate(frames, { fill: "both", ...timing });
    running.add(a);
    a.addEventListener("finish", () => {
      if ([...running].every((r) => r.playState === "finished")) settle();
    });
  }
  return finish;
}

/** Sets inline styles for a turn. The returned function puts back what was there. */
function hold(el: HTMLElement | null | undefined, styles: Record<string, string>) {
  if (!el) return () => {};
  const before = Object.keys(styles).map(
    (key) => [key, el.style.getPropertyValue(key)] as const
  );
  for (const key in styles) el.style.setProperty(key, styles[key]!);
  return () => {
    for (const [key, value] of before) el.style.setProperty(key, value);
  };
}

const logoOf = (el: Element) => el.querySelector("[data-point-to-ask-logo]");

/** The label's words over the surface that is turning from or to the label. */
function ghostOf(label: HTMLElement, surface: HTMLElement) {
  const at = rect(label);
  const ghost = label.cloneNode(true) as HTMLElement;
  ghost.setAttribute("aria-hidden", "true");
  Object.assign(ghost.style, {
    position: "fixed",
    left: `${at.left}px`,
    top: `${at.top}px`,
    width: `${at.width}px`,
    transform: "none",
    visibility: "visible",
    background: "none",
    borderColor: "transparent",
    boxShadow: "none",
    pointerEvents: "none",
  });
  logoOf(ghost)?.setAttribute("style", "visibility:hidden");
  surface.parentElement!.append(ghost);
  return ghost;
}

/**
 * Where the label is for a surface at `at`. A label farther away than half the
 * screen (a whole window was picked) keeps its size but not its place, so the
 * surface opens where it stands instead of crossing the screen.
 */
function labelEnd(label: HTMLElement, at: DOMRect) {
  const l = rect(label);
  const near = Math.abs(l.top - at.top) <= window.innerHeight / 2;
  return { l, dx: near ? l.left - at.left : 0, dy: near ? l.top - at.top : 0 };
}

/** The move that puts `logo` where the label's is, inside a surface already moved to the label. */
function logoAtLabel(label: HTMLElement, l: DOMRect, logo: Element, surface: DOMRect) {
  const mark = logoOf(label);
  if (!mark) return null;
  const from = rect(mark),
    to = rect(logo);
  return move(
    from.left - l.left - (to.left - surface.left),
    from.top - l.top - (to.top - surface.top),
    from.width / to.width
  );
}

/** The label becomes the composer. */
export function startPickMorph(
  label: HTMLElement,
  shell: HTMLElement,
  place: HTMLElement | null,
  done?: () => void
): CancelMotion | null {
  if (typeof shell.animate !== "function") return null;
  const r = rect(shell);
  const { l, dx, dy } = labelEnd(label, r);
  if (!l.width || !r.width) return null;
  const spatial = { duration: PICK_MS, easing: EASE_OUT };
  const logo = logoOf(shell);
  const logoFrom = logo && logoAtLabel(label, l, logo, r);
  const ghost = ghostOf(label, shell);
  // A panel above its target stands on its lower edge: its room stays while what is drawn grows.
  const release = hold(place, { height: `${rect(place ?? shell).height}px` });
  return play(
    [
      [
        shell,
        [
          {
            width: `${l.width}px`,
            height: `${l.height}px`,
            transform: move(dx, dy),
            boxShadow: getComputedStyle(label).boxShadow,
          },
          { width: `${r.width}px`, height: `${r.height}px`, transform: move(0, 0) },
        ],
        spatial,
      ],
      [
        logoFrom ? logo : null,
        [
          { transform: logoFrom ?? "none", transformOrigin: "0 0" },
          { transform: move(0, 0), transformOrigin: "0 0" },
        ],
        spatial,
      ],
      [
        ghost,
        [
          { transform: move(dx + r.left - l.left, dy + r.top - l.top) },
          { transform: move(r.left - l.left, r.top - l.top) },
        ],
        spatial,
      ],
      [ghost, ...fadeOut(80)],
      ...[...shell.querySelectorAll("textarea, button")].map(
        (el): Spec => [el, ...fadeIn(180, 60)]
      ),
    ],
    () => (ghost.remove(), release(), done?.())
  );
}

/** Where the compact composer and what it holds were, for the card to start from. */
export type ComposerSnapshot = {
  top: number;
  height: number;
  logo: DOMRect | null;
  text: { left: number; top: number } | null;
};

export function snapshotComposer(shell: HTMLElement): ComposerSnapshot {
  const field = shell.querySelector("textarea");
  const logo = logoOf(shell);
  let text: ComposerSnapshot["text"] = null;
  if (field) {
    const at = rect(field),
      style = getComputedStyle(field);
    text = {
      left: at.left + parseFloat(style.paddingLeft),
      top: at.top + parseFloat(style.paddingTop) - field.scrollTop,
    };
  }
  const { top, height } = rect(shell);
  return { top, height, logo: logo && rect(logo), text };
}

/** The composer becomes the card: its words become the question, its row the card's composer. */
export function startExpandMorph(
  anchor: HTMLElement,
  card: HTMLElement,
  composer: HTMLElement | null,
  viewport: HTMLElement | null,
  from: ComposerSnapshot
): CancelMotion | null {
  const at = rect(card);
  if (
    typeof card.animate !== "function" ||
    from.height <= 0 ||
    at.height <= from.height + 4
  )
    return null;
  const q = (s: string) => card.querySelector<HTMLElement>(s);
  const inner = card.firstElementChild as HTMLElement | null;
  const header = inner?.firstElementChild;
  const logo = header && logoOf(header);
  const bubble = q(".comma-chat-user-bubble");
  const shell = composer?.querySelector<HTMLElement>('[data-testid="ai-input-shell"]');
  const spatial = { duration: EXPAND_MS, easing: EASE_DRAWER };
  // Measured before anything is held or moved.
  const logoAt = logo && rect(logo);
  const shellAt = shell && rect(shell);
  const inset = composer ? getComputedStyle(composer).paddingInlineStart : "0px";
  // The card starts over the composer. One that opens upwards moves its top edge from there, and
  // what travels inside it with it.
  const dy = from.top - at.top;
  let words: string | null = null;
  if (bubble && from.text) {
    const b = rect(bubble),
      style = getComputedStyle(bubble);
    words = move(
      from.text.left - b.left - parseFloat(style.paddingLeft),
      from.text.top - dy - b.top - parseFloat(style.paddingTop)
    );
  }
  // Under a question of many lines the logo would cross the words on its way up: it fades in instead.
  const logoFrom =
    from.logo && from.text && from.logo.top > from.text.top + from.logo.height
      ? null
      : from.logo;
  const ink = getComputedStyle(card).color;
  const scroll = viewport?.parentElement;
  const fits = viewport && viewport.scrollHeight <= viewport.clientHeight + 1;
  const release = [
    // The card is laid out at its full height at once. Only what is drawn grows.
    hold(anchor, { height: `${at.height}px` }),
    hold(card, { position: "absolute", "inset-inline": "0", top: "0" }),
    hold(inner, { height: `${at.height}px` }),
    // The question starts in the composer's row, outside the transcript.
    hold(scroll, { position: "relative", "z-index": "1" }),
    ...(fits
      ? [
          hold(scroll, { overflow: "visible" }),
          hold(viewport, { overflow: "visible" }),
          hold(card.querySelector<HTMLElement>(".comma-chat-thread"), {
            overflow: "visible",
          }),
        ]
      : []),
  ];
  return play(
    [
      [
        card,
        [
          { top: `${dy}px`, height: `${from.height}px`, borderRadius: "19px" },
          { top: "0px", height: `${at.height}px`, borderRadius: "16px" },
        ],
        spatial,
      ],
      [
        logoFrom && logoAt ? logo : null,
        logoFrom && logoAt
          ? [
              {
                transform: move(
                  logoFrom.left - logoAt.left,
                  logoFrom.top - dy - logoAt.top,
                  logoFrom.width / logoAt.width
                ),
                transformOrigin: "0 0",
              },
              { transform: move(0, 0), transformOrigin: "0 0" },
            ]
          : [],
        spatial,
      ],
      [logoFrom ? null : logo, ...fadeIn(180, 60)],
      [header, [{ borderColor: "transparent" }, {}], { duration: 180, delay: 60 }],
      ...[...(header?.querySelectorAll("[data-point-to-ask-text], button") ?? [])].map(
        (el): Spec => [el, ...fadeIn(180, 60)]
      ),
      [
        words ? bubble : null,
        [{ transform: words ?? "none" }, { transform: move(0, 0) }],
        spatial,
      ],
      [words ? bubble : null, [{ color: ink }, {}], { duration: 50, delay: 16 }],
      [
        words ? bubble : null,
        [{ opacity: 0 }, { opacity: 1 }],
        { duration: 80, easing: "linear", pseudoElement: "::before" },
      ],
      [
        shellAt ? composer : null,
        [
          {
            transform: move(0, at.top - (shellAt?.top ?? 0)),
            paddingInline: "0px",
          },
          { transform: move(0, 0), paddingInline: inset },
        ],
        spatial,
      ],
      [
        shell,
        [
          {
            borderColor: "transparent",
            backgroundColor: "transparent",
            boxShadow: "none",
          },
          {},
        ],
        { duration: 180, delay: 60, easing: EASE_OUT },
      ],
      [shell?.querySelector("textarea"), ...fadeIn(170, 110)],
      [
        q(".comma-chat-activity-slot"),
        [
          {
            opacity: 0,
            transform: "translateY(8px) scale(0.97)",
            transformOrigin: "0 100%",
          },
          {
            opacity: 1,
            transform: "translateY(0) scale(1)",
            transformOrigin: "0 100%",
          },
        ],
        { duration: 180, delay: 100, easing: EASE_OUT },
      ],
    ],
    () => release.toReversed().forEach((put) => put())
  );
}

/** The thinking bubble, `width` wide, becomes the answer's bubble. */
export function startAnswerMorph(
  bubble: HTMLElement,
  width: number
): CancelMotion | null {
  if (typeof bubble.animate !== "function" || width <= 0) return null;
  const timing = { duration: GROW_MS, easing: EASE_OUT };
  return play([
    [
      bubble,
      [{ right: `${rect(bubble).width - width}px` }, { right: "0px" }],
      { ...timing, pseudoElement: "::before" },
    ],
    ...[...bubble.children].map((el): Spec => [el, ...fadeIn(160, 40)]),
  ]);
}

/** The transcript goes from the height it is drawn at to its new one, the card with it. */
export function startGrow(
  viewport: HTMLElement,
  from: number,
  to: number,
  done: () => void
) {
  return play(
    [
      [
        viewport,
        [{ height: `${from}px` }, { height: `${to}px` }],
        { duration: GROW_MS, easing: EASE_OUT },
      ],
    ],
    done
  );
}

/**
 * The composer or the card goes back to the label from where it is `shown`, then the label goes. Nothing is put back at the end:
 * `ended` takes the surface away.
 */
export function startCloseMorph(
  label: HTMLElement,
  surface: HTMLElement,
  place: HTMLElement | null,
  shown: DOMRect,
  ms: number,
  ended: () => void
): CancelMotion | null {
  if (typeof surface.animate !== "function") return null;
  const r = rect(surface);
  const { l, dx, dy } = labelEnd(label, r);
  if (!l.width || !r.width) return null;
  const spatial = { duration: ms, easing: EASE_DRAWER };
  const gone = fadeOut(80, ms - 80);
  const inner = surface.firstElementChild as HTMLElement | null;
  const card = surface.dataset.testid === "point-to-ask-card";
  // The card's header says what the label says: it moves there whole. The composer has only the logo to move.
  const mark = card
    ? surface.querySelector("[data-point-to-ask-badge]")
    : logoOf(surface);
  const markLogo = mark && (card ? logoOf(mark) : mark);
  const markTo = markLogo && logoAtLabel(label, l, markLogo, r);
  const ghost = card ? null : ghostOf(label, surface);
  const contents = card
    ? [
        ...surface.querySelectorAll(
          "[data-point-to-ask-header] button, [data-point-to-ask-body]"
        ),
      ]
    : [...surface.querySelectorAll("textarea, button")];
  surface.style.overflow = "hidden";
  hold(place, { height: `${rect(place ?? surface).height}px` });
  if (card && inner) inner.style.width = `${r.width - 2}px`;
  return play(
    [
      [
        surface,
        [
          {
            width: `${shown.width}px`,
            height: `${shown.height}px`,
            transform: move(shown.left - r.left, shown.top - r.top),
            borderRadius: card ? "16px" : "19px",
          },
          {
            width: `${l.width}px`,
            height: `${l.height}px`,
            transform: move(dx, dy),
            borderRadius: `${l.height / 2}px`,
            boxShadow: getComputedStyle(label).boxShadow,
          },
        ],
        spatial,
      ],
      [surface, ...gone],
      [
        markTo ? mark : null,
        [
          { transform: move(0, 0), transformOrigin: "0 0" },
          { transform: markTo ?? "none", transformOrigin: "0 0" },
        ],
        spatial,
      ],
      [
        ghost,
        [
          { transform: move(r.left - l.left, r.top - l.top) },
          { transform: move(dx + r.left - l.left, dy + r.top - l.top) },
        ],
        spatial,
      ],
      [
        ghost,
        [
          { opacity: 0 },
          { opacity: 0, offset: 0.25 },
          { opacity: 1, offset: 0.6 },
          { opacity: 1, offset: 0.67 },
          { opacity: 0 },
        ],
        { duration: ms },
      ],
      [
        surface.querySelector("[data-point-to-ask-header]"),
        [{}, { borderColor: "transparent" }],
        { duration: 80 },
      ],
      ...contents.map((el): Spec => [el, ...fadeOut(80)]),
    ],
    () => ghost?.remove(),
    ended
  );
}
