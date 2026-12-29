/**
 * Shared motion tokens for direct, interruptible interface feedback.
 * Durations are expressed in milliseconds for CSS generation and JS consumers.
 */
export type MessageSendSpringConfig = {
  /** Undamped period in seconds. A larger response gives slower motion. */
  response: number;
  /** Below 1 rebounds, 1 is critical damping, above 1 settles without rebound. */
  dampingRatio: number;
  /** Normalized progress per second at release. */
  initialVelocity: number;
  delayMs: number;
  /** Soft limit on travel past the destination, in CSS pixels. */
  maxOvershootPx: number;
};

export type MessageSendMotionConfig = Record<
  "width" | "position" | "height",
  MessageSendSpringConfig
> & {
  widthCurve: {
    mode: "spring" | "bezier";
    durationMs: number;
    x1: number;
    y1: number;
    x2: number;
    y2: number;
  };
  surfacePulse: {
    response: number;
    dampingRatio: number;
    delayMs: number;
    amount: number;
  };
};

/** Independent curves share a clock, but each owns its shape and start time. */
export const motionMessageSend: MessageSendMotionConfig = {
  widthCurve: { mode: "spring", durationMs: 440, x1: 0.42, y1: 0, x2: 1, y2: 1 },
  surfacePulse: { response: 0.76, dampingRatio: 0.93, delayMs: 0, amount: 0.3 },
  width: {
    response: 0.34,
    dampingRatio: 0.86,
    initialVelocity: 3.4,
    delayMs: 0,
    maxOvershootPx: 0,
  },
  position: {
    response: 0.44,
    dampingRatio: 0.99,
    initialVelocity: 0,
    delayMs: 20,
    maxOvershootPx: 8,
  },
  height: {
    response: 0.38,
    dampingRatio: 0.96,
    initialVelocity: 0,
    delayMs: 0,
    maxOvershootPx: 4,
  },
};

export const motionDuration = {
  feedbackIn: 120,
  stateChange: 150,
  feedbackOut: 180,
  /** Icon travelling to its held press position (translate/rotate/colour). */
  pressTravel: 50,
  /** Release: back through rest, small overshoot, then settle. */
  pressRecoil: 150,
  tooltipEnter: 150,
  tooltipExit: 125,
  tooltipHandoff: 80,
  hoverCardEnter: 190,
  hoverCardExit: 140,
  iconSwap: 250,
  dialogEnter: 180,
  dialogExit: 130,
  imageFilmstrip: 400,
  revealItem: 100,
  revealStagger: 30,
  spatialMove: 200,
  replyDraw: 600,
  /**
   * A reply thread lifting out of the transcript: each message travels from
   * where it sat to the gathered stack above the composer. Long enough to
   * follow every bubble to its new place, as iMessage does.
   */
  replyThreadEnter: 380,
  /** The thread settling back into the transcript; quicker, the eye already knows the way. */
  replyThreadExit: 220,
  menuEnter: 120,
  menuExit: 80,
  /** Settling time before a pointer-driven preview handoff. */
  pointerIntent: 100,
  submenuOpenDelay: 80,
  submenuCloseDelay: 80,
  /** How long a paused pointer inside a submenu's safe triangle holds it open before releasing to the row underneath. */
  submenuSafeAreaIdle: 280,
  loginStageEnter: 750,
  loginStageExit: 380,
  caretBlink: 1100,
  loadingShine: 1600,
  /** One turn of a running Task's status glyph; iOS and Android turn at the same pace. */
  taskStatusSpin: 2400,
  /** Toast retimes sonner's 400ms default: strong ease-out in, faster out. */
  toastEnter: 250,
  toastExit: 200,
  /**
   * A transfer bar gliding to its next reading. Readings arrive about once a
   * second, so a linear glide just under that reads as continuous progress.
   */
  progressFill: 900,
  /**
   * A toggled corner panel (Drive transfers) shares the toast's direction but
   * is opened many times a session, so it runs shorter than a toast's arrival.
   */
  panelEnter: 150,
  panelExit: 100,
  /**
   * A state trading places with the next (a Task's Needs Review → Done): the
   * old state clears first, then the new one arrives, so the two never overlap
   * and nothing appears from nowhere. Controls that leave with the old state
   * take the exit. A refined Task title (`TitleSwap`) takes the same pair, its
   * arrival held back a revealStagger so the old text is mostly gone first.
   */
  stateSwapExit: 100,
  stateSwapEnter: 150,
  /**
   * A disclosure chevron turning to point where its list is headed. It leads
   * the fold it announces rather than matching it: the glyph is one small
   * rotation the eye resolves at once, so pacing it to the panel's own
   * stateChange leaves it hanging after the turn has already read.
   */
  disclosureTurn: 100,
  /**
   * A playing video's floating window. It arrives on its own, when the video
   * leaves the reader's view, so it settles in like a toast; it leaves faster,
   * because by then the video is already back in its own frame.
   */
  pictureInPictureEnter: 250,
  pictureInPictureExit: 150,
  /**
   * A Routine card the member dismissed: it fades and shrinks away where it
   * sits, then the cards below glide up into its place rather than jump.
   */
  routineDismissFade: 120,
  routineDismissClose: 220,
  /**
   * The cleared Routines arriving once the last card has gone: its mark pops
   * in and its line fades in with it, while the confetti is thrown.
   */
  routineClearedEnter: 320,
  /**
   * A tab closed from the pointer: it fades and shrinks where it stood while
   * the tabs after it glide into its place (spatialMove).
   */
  tabCloseFade: 120,
  /**
   * First-launch onboarding. Before anything else, the screen dims from the
   * desktop (or the product) into the onboarding's light: slowly, so it is
   * felt rather than watched.
   */
  onboardingDim: 3000,
  /**
   * The Comma mark arriving in the middle of the dimmed screen. Unhurried: it
   * is the first thing the onboarding shows.
   */
  onboardingLogoEnter: 900,
  /** The welcome and Start, each arriving under the mark. */
  onboardingIntroPartEnter: 700,
  /** From the welcome starting to arrive to Start starting to arrive. */
  onboardingIntroStagger: 280,
  /** How long Start, once it has appeared, waits before the onboarding begins by itself. */
  onboardingAutoStart: 8000,
  /** The mark moving up from the middle to head the conversation. */
  onboardingLogoTravel: 640,
  /** From the mark settling at the top to Comma's first line. */
  onboardingFirstLine: 400,
  /** Gap between one of Comma's bubbles being sent and the next one. */
  onboardingBubbleStagger: 2500,
  /**
   * The onboarding thread making room, as a chat does: what is already there
   * glides to where a card arriving or leaving puts it.
   */
  onboardingSettle: 440,
  /** From the user's reply landing to Comma answering it. */
  onboardingReplyBeat: 1000,
  /** From Comma's last line landing to the light that clears it for the welcome page. */
  onboardingWelcomeBeat: 1200,
  /**
   * From Comma's last line landing to the conversation stepping back for the
   * Open Comma shortcut: time to read what Comma said last.
   */
  onboardingShortcutBeat: 3500,
  /**
   * A white light sweeping up the screen, clearing the conversation for the
   * welcome page. Quick, but slow enough to follow as one stroke of light.
   */
  onboardingSweep: 1000,
  /** Reduced-motion white flash replacing the onboarding sweep. */
  onboardingFlash: 450,
  /** The light field and the dim fading away to reveal what lies behind. */
  onboardingExit: 600,
  /**
   * The onboarding's last step: from the Side Chat shortcut's keys all
   * pressed (green, the step's words the success) to the light that clears
   * the step for the welcome page.
   */
  onboardingShortcutDone: 800,
  /** How long the note that a wrong key was pressed stays. */
  onboardingKeyHint: 3000,
  /**
   * The light field changing intensity between stages, and each step deeper
   * it takes as the setup goes on.
   */
  onboardingLightShift: 1200,
  /** One slow drift loop of a light-field glow; each glow runs a multiple. */
  onboardingLightDrift: 30000,
} as const;

export const motionEasing = {
  iconSwap: "ease-in-out",
  generatedMediaSwap: "cubic-bezier(0.77, 0, 0.175, 1)",
  spatialMove: "cubic-bezier(0.77, 0, 0.175, 1)",
  smoothOut: "cubic-bezier(0.16, 1, 0.3, 1)",
  surfaceSmoothOut: "cubic-bezier(0.22, 1, 0.36, 1)",
  /** iOS drawer curve: fast start, long even deceleration with no hover. */
  drawer: "cubic-bezier(0.32, 0.72, 0, 1)",
  /** Gentle symmetric in-out for travel that starts from rest mid-sequence. */
  softInOut: "cubic-bezier(0.4, 0, 0.2, 1)",
  /**
   * Press travel. Near-linear with soft ends: the glyph leaves rest at once,
   * holds an even pace, and lands without a bump. Colour rides the same curve,
   * so the darkening and the movement read as one push rather than two.
   */
  pressTravel: "cubic-bezier(0.05, 0, 0.55, 0.85)",
  /**
   * Press release. Starts from a standstill, so it must start slow — a curve
   * that dumps half its travel into the first frame reads as a flicker on
   * anything that isn't moving fast enough to blur, colour above all. Crosses
   * rest just past halfway, overshoots ~6%, settles.
   */
  pressRecoil: "cubic-bezier(0.25, 0.3, 0.25, 1.32)",
  /**
   * Accelerating exit. Every other curve here decelerates, which is right for
   * something arriving and wrong for something leaving: a dismissed surface
   * that eases out reads as hesitating. Pair with a duration shorter than the
   * matching enter.
   */
  sharpIn: "cubic-bezier(0.4, 0, 1, 1)",
  /**
   * A contextual icon trading places with another in the same spot: both stay
   * mounted and cross-fade, the arriving one growing out of a blur.
   */
  contextualIcon: "cubic-bezier(0.2, 0, 0, 1)",
  /**
   * A slow, even in-out (a sine): a change meant to be felt rather than
   * watched, such as the screen dimming as the onboarding begins.
   */
  calmInOut: "cubic-bezier(0.37, 0, 0.63, 1)",
  /**
   * A soft ease-out (a cubic) for an arrival meant to be unhurried, such as
   * the onboarding's welcome. It spends its time more evenly than smoothOut,
   * so a long duration reads as calm rather than as a quick arrival with a
   * long settle.
   */
  calmOut: "cubic-bezier(0.33, 1, 0.68, 1)",
  /**
   * A strong in-out for a stroke of light across the screen: it gathers at
   * one edge, is fastest crossing the middle, and eases out past the other.
   */
  lightSweep: "cubic-bezier(0.65, 0, 0.35, 1)",
} as const;

/** Updates a second that a looping animation moves at most, whatever the display's refresh rate. */
export const motionLoopRate = 60;

/**
 * `curve` over a keyframe segment of `ms`, as a `linear()` staircase that holds
 * each value for a frame of `motionLoopRate`: the same motion, but a 120 or 240
 * Hz display draws it no more often than a 60 Hz one. Looping animations use
 * these (`pnpm check:foundation` holds them to it); a timing function applies
 * to each keyframe segment, so `ms` is a segment's duration, not the loop's.
 */
export function loopEasing(curve: string, ms: number): string {
  const ease = easingFunction(curve);
  const count = Math.max(2, Math.floor((ms * motionLoopRate) / 1000));
  const holds = Array.from({ length: count }, (_, index) => {
    const from = round((index / count) * 100, 3);
    const to = round(((index + 1) / count) * 100, 3);
    return `${round(ease(index / (count - 1)), 4)} ${from}% ${to}%`;
  });
  return `linear(${holds.join(", ")})`;
}

const round = (value: number, digits: number) => Number(value.toFixed(digits));

const bezier = (t: number, a: number, b: number) =>
  3 * a * t * (1 - t) ** 2 + 3 * b * t ** 2 * (1 - t) + t ** 3;

const namedCurves: Record<string, string> = {
  ease: "cubic-bezier(0.25, 0.1, 0.25, 1)",
  "ease-in": "cubic-bezier(0.42, 0, 1, 1)",
  "ease-out": "cubic-bezier(0, 0, 0.58, 1)",
  "ease-in-out": "cubic-bezier(0.42, 0, 0.58, 1)",
  linear: "cubic-bezier(0, 0, 1, 1)",
};

/** `curve` as a function, for what is drawn frame by frame. */
export function easingFunction(curve: string): (progress: number) => number {
  const match = /^cubic-bezier\(([^)]*)\)$/.exec(namedCurves[curve] ?? curve);
  const points = match?.[1]?.split(",").map(Number) ?? [];
  if (points.length !== 4 || points.some((point) => !Number.isFinite(point)))
    throw new RangeError(
      `loopEasing needs a cubic-bezier or a named curve, not ${curve}`
    );
  const [x1, y1, x2, y2] = points as [number, number, number, number];
  return (progress) => {
    // x(t) rises with t, so bisection finds the t at this progress.
    let low = 0;
    let high = 1;
    for (let step = 0; step < 40; step += 1) {
      const middle = (low + high) / 2;
      if (bezier(middle, x1, x2) < progress) low = middle;
      else high = middle;
    }
    return bezier((low + high) / 2, y1, y2);
  };
}

/**
 * Timing functions of the eased loops, each over its keyframe segment
 * (`loopEasing`). Linear loops use `steps()`, one per frame of `motionLoopRate`.
 */
export const motionLoop = {
  /** The mascot's eyes drifting between two poses, one way per loading shine. */
  mascotDrift: loopEasing(motionEasing.softInOut, motionDuration.loadingShine),
  /** The mascot's eyes swaying between two poses, one way per caret blink. */
  mascotSway: loopEasing(motionEasing.softInOut, motionDuration.caretBlink),
  /** The mascot's eyes pulsing out and back, each half of a caret blink. */
  mascotPulse: loopEasing(motionEasing.softInOut, motionDuration.caretBlink / 2),
  /** The squeezed mascot's eyes shaking, a few frames each way. */
  mascotShake: loopEasing(motionEasing.softInOut, motionDuration.caretBlink * 0.06),
  /** The thinking bubble swelling and settling, 1.8 s each way. */
  thinkingBreathe: loopEasing(motionEasing.spatialMove, 1800),
  /** The Comma mark's 2 s zoom into the next comma. */
  logoZoom: loopEasing(motionEasing.spatialMove, 2000),
  /** A shortcut being recorded wiggling, one way per state change. */
  shortcutWiggle: loopEasing(motionEasing.iconSwap, motionDuration.stateChange),
  /** A skeleton's shimmer crossing it. */
  skeletonShimmer: loopEasing(motionEasing.iconSwap, 1400),
  /** Unconnected Meetings card 3D logo flip: accelerating first half (250 ms). */
  calendarFlipOut: loopEasing("cubic-bezier(0.55, 0, 1, 0.6)", 250),
  /** Unconnected Meetings card 3D logo flip: decelerating second half (250 ms). */
  calendarFlipIn: loopEasing("cubic-bezier(0, 0.4, 0.25, 1)", 250),
} as const;

/**
 * Scales things are pressed, enter or leave at. Something that enters or leaves
 * by its size keeps its whole scale range and is never seen at half of it or
 * less: its opacity follows its scale, 0 at 0.5 or below, 1 at full size.
 */
export const motionScale = {
  pressed: 0.98,
  tactilePressed: 0.96,
  actionPressed: 0.94,
  tooltipEnter: 0.97,
  menuEnter: 0.98,
  menuExit: 0.99,
  commandPaletteExit: 0.96,
  /** An off-screen reply thread bubble settling away toward its place in the timeline. */
  replyThreadExit: 0.96,
  revealItem: 0.97,
  loginStage: 0.9,
  /** Active verification cell; Figma 52px over the 47px rest size. */
  loginCodeActive: 1.106,
  /** Press / digit-enter feedback. Subtle enough for a 6-cell OTP row. */
  loginCodePress: 0.97,
  /** The floating video window grows from, and shrinks back to, its docked corner. */
  pictureInPicture: 0.96,
  /** An onboarding card popping in under Comma's question, and leaving. */
  onboardingCard: 0.98,
  /** The onboarding's Comma mark arriving in the middle of the screen. */
  onboardingLogo: 0.96,
  /** A dismissed Routine card shrinking as it fades out. */
  routineDismiss: 0.96,
  /** A closed tab shrinking as it fades out. */
  tabClose: 0.96,
  /** The mark of the cleared Routines popping in as its confetti is thrown. */
  routineClearedMark: 0.5,
} as const;

/** Pixel distances travelled by moving surfaces during stage transitions. */
export const motionDistance = {
  menuEnter: 2,
  loginStageShift: 8,
  revealItem: 8,
  /** Directional nudge a pressed navigation arrow travels along its own axis. */
  navPressShift: 2,
  /** Sideways travel of a reply thread handing over to the next pending card. */
  replyThreadAdvance: 48,
} as const;

/** Rotations applied to icons whose glyph itself describes the action. */
export const motionRotate = {
  /** Sweep a pressed reload arrow turns, in its own arrow direction. */
  refreshPress: 75,
} as const;

/** Gaussian blur radii applied to surfaces entering or leaving a stage. */
export const motionBlur = {
  menuEnter: 2,
  loginStage: 8,
  /** A contextual icon or small label arriving out of soft focus. */
  revealItem: 4,
} as const;

/**
 * Login verification-code error reminder. Unit mass spring; `amplitude` is the
 * initial offset in px, `stagger` is the per-cell start delay in ms.
 */
export const motionLoginCodeError = {
  stiffness: 910,
  damping: 18,
  amplitude: 12,
  stagger: 8,
} as const;

/**
 * Comma mascot soft-body return spring. The mesh adds positional constraints,
 * while this unit-mass spring supplies the organic release and overshoot.
 */
export const motionMascotElastic = {
  mass: 1,
  stiffness: 130,
  damping: 8,
} as const;

/**
 * Shell rail fold: the Home rails and the app sidebar. Unit-mass spring on the
 * fold progress, 0 open to 1 shut. Just under critical damping, it covers 95%
 * of the way in about 250ms and settles without a visible overshoot.
 */
export const motionRailFold = {
  stiffness: 275,
  damping: 30,
} as const;

/**
 * Notch width preview in Settings: the shell settling after an arrow key, a
 * reset, or a release past its limits. Unit-mass spring at damping ratio 0.9,
 * about 200ms to land, so a held key reads as one continuous glide and a
 * rubber-banded edge returns without a visible bounce.
 */
export const motionNotchResize = {
  stiffness: 520,
  damping: 41,
} as const;

/**
 * A widget being made: a fine grid that divides its card evenly, on which pens
 * draw the blocks of a page, one layout after another. In a scene each pen's
 * light goes along the lines of `path` to a corner of its block, leaving a trail
 * that fades; there it parts in two, which draw the block's edges both ways
 * round and meet at the corner across, `to`. The block then lights up, its
 * `bars` (`[column, foot, cells high]`) rise from its foot, and all of it goes
 * back into the light, which leaves for the next scene from where it is. The
 * lights a scene ends with stand where the next one's set off, and the last
 * scene's where the first one's do.
 */
export const motionWidgetGrid = {
  /** In ms; everything in a scene takes one or more of these, on `motionEasing.lightSweep`. */
  beat: 420,
  /** A scene's beats, and what each pen starts after the one before it. */
  scene: 8,
  stagger: 0.25,
  /** How strong and how large a light at rest is; one on its way is 1. */
  dim: 0.5,
  small: 0.8,
  rows: 7,
  regular: {
    columns: 7,
    scenes: [
      [
        {
          path: [
            [1, 5],
            [1, 1],
          ],
          to: [6, 2],
          bars: [],
        },
        {
          path: [
            [6, 4],
            [6, 6],
          ],
          to: [1, 3],
          bars: [
            [2, 6, 1],
            [3, 6, 1],
            [4, 6, 2],
          ],
        },
      ],
      [
        {
          path: [
            [1, 3],
            [1, 6],
          ],
          to: [3, 1],
          bars: [],
        },
        {
          path: [
            [6, 2],
            [6, 1],
          ],
          to: [4, 6],
          bars: [],
        },
      ],
      [
        {
          path: [
            [3, 1],
            [1, 1],
          ],
          to: [6, 4],
          bars: [
            [2, 4, 1],
            [3, 4, 2],
            [4, 4, 1],
          ],
        },
        {
          path: [
            [4, 6],
            [6, 6],
          ],
          to: [1, 5],
          bars: [],
        },
      ],
    ],
  },
  large: {
    columns: 14,
    scenes: [
      [
        {
          path: [
            [1, 3],
            [1, 1],
            [5, 1],
          ],
          to: [1, 4],
          bars: [],
        },
        {
          path: [
            [7, 4],
            [6, 4],
          ],
          to: [13, 1],
          bars: [
            [7, 4, 1],
            [8, 4, 1],
            [9, 4, 2],
            [10, 4, 1],
            [11, 4, 2],
          ],
        },
        {
          path: [
            [1, 4],
            [1, 5],
          ],
          to: [13, 6],
          bars: [],
        },
      ],
      [
        {
          path: [
            [1, 4],
            [1, 1],
          ],
          to: [8, 6],
          bars: [
            [2, 6, 1],
            [3, 6, 2],
            [4, 6, 2],
            [5, 6, 3],
            [6, 6, 4],
          ],
        },
        {
          path: [
            [13, 1],
            [9, 1],
          ],
          to: [13, 3],
          bars: [],
        },
        {
          path: [
            [13, 6],
            [9, 6],
          ],
          to: [13, 4],
          bars: [],
        },
      ],
      [
        {
          path: [
            [13, 3],
            [13, 1],
          ],
          to: [1, 3],
          bars: [],
        },
        {
          path: [
            [8, 6],
            [6, 6],
          ],
          to: [1, 4],
          bars: [],
        },
        {
          path: [
            [13, 4],
            [13, 6],
          ],
          to: [7, 4],
          bars: [],
        },
      ],
    ],
  },
} as const;

/**
 * The page of a widget just made: the lights still on the grid run together at
 * its middle in `gather` ms from wherever they are, while the card draws in to
 * `from`; there they burst into a sheen that crosses the card both ways, the
 * page comes in, and the card springs back to its size. All of it is over
 * after `duration`.
 */
export const motionWidgetCast = {
  gather: 190,
  duration: 700,
  from: 0.965,
  /** The spring back: SwiftUI's response, in ms, and damping fraction. */
  response: 300,
  damping: 0.5,
} as const;

/**
 * The last Routine card cleared: a party popper at each side of the rail
 * throws paper and ribbons up and across it. A throw spends itself against the
 * air, then the pieces drift down, sway and fade. Distances are in CSS pixels,
 * speeds per second, times in ms.
 */
export const motionRoutineCleared = {
  /** Pieces each popper throws. */
  pieces: 22,
  /** The pieces leave a popper within this long of each other. */
  delay: [0, 110],
  /** A piece's time in the air, from the quickest to the slowest. */
  flight: [1800, 2800],
  /** Share of its flight a piece stays whole before it fades out. */
  fadeFrom: 0.62,
  /** How fast the air spends a throw: the share of its speed lost a second. */
  drag: 4.2,
  /** How far a throw carries, as a share of the rail's width, and its limit. */
  reach: [0.5, 1.25],
  reachLimit: 400,
  /** The throw's angle above the horizontal, in degrees. */
  angle: [50, 84],
  /** How far under the line the poppers stand, so the throw rises past it. */
  drop: 48,
  /** How fast a spent piece drifts down. */
  fall: [70, 135],
  /** Side to side sway of a drifting piece: its width and its turns a second. */
  sway: [3, 9],
  swayRate: [0.6, 1.1],
  /** Turns a second a piece spins, and a paper flips over. */
  spin: [0.4, 1.4],
  flip: [0.9, 1.7],
  /** Positions each flight is drawn through. */
  samples: 24,
} as const;

/**
 * Milliseconds in a CSS time read back from a custom property. Minified CSS
 * may rewrite `180ms` as `.18s`, so the unit decides the scale.
 */
export function cssTimeMs(value: string): number {
  const time = value.trim();
  const amount = Number.parseFloat(time);
  return time.endsWith("ms") || !time.endsWith("s") ? amount : amount * 1000;
}

/**
 * Runs `done` once the finite animations on `element` and its subtree have
 * finished or been cancelled, including any that start while they run. With
 * none running, `done` runs at once. Where the DOM has no animation engine
 * (jsdom has no document timeline), `done` runs after `fallbackMs` on the UI
 * clock. Returns a cancel function.
 */
export const commaReducedMotionAttribute = "data-comma-reduced-motion";

/**
 * Publishes Comma's effective reduced-motion state on the root: "true" while
 * motion is reduced, and no attribute otherwise. The reduced-motion rules
 * apply to every element under the root; while the attribute is absent, each
 * element rejects them without checking them.
 */
export function writeDocumentReducedMotion(reduced: boolean): void {
  const root = document.documentElement;
  if (reduced) {
    if (root.getAttribute(commaReducedMotionAttribute) !== "true") {
      root.setAttribute(commaReducedMotionAttribute, "true");
    }
  } else if (root.hasAttribute(commaReducedMotionAttribute)) {
    root.removeAttribute(commaReducedMotionAttribute);
  }
}

const reducedMotionQuery = "(prefers-reduced-motion: reduce)";

/** Returns whether motion should be reduced by system preference or Comma setting. */
export function isReducedMotionEnabled(): boolean {
  const manuallyReduced =
    typeof document !== "undefined" &&
    document.documentElement.getAttribute(commaReducedMotionAttribute) === "true";
  const systemReduced =
    typeof window !== "undefined" &&
    typeof window.matchMedia === "function" &&
    window.matchMedia(reducedMotionQuery).matches;

  return manuallyReduced || systemReduced;
}

/** Subscribes to both the system media query and Comma's root appearance setting. */
export function subscribeToReducedMotion(onChange: () => void): () => void {
  const mediaQuery =
    typeof window !== "undefined" && typeof window.matchMedia === "function"
      ? window.matchMedia(reducedMotionQuery)
      : null;
  mediaQuery?.addEventListener("change", onChange);

  const observer =
    typeof document !== "undefined" && typeof MutationObserver !== "undefined"
      ? new MutationObserver(onChange)
      : null;
  observer?.observe(document.documentElement, {
    attributeFilter: [commaReducedMotionAttribute],
    attributes: true,
  });

  return () => {
    mediaQuery?.removeEventListener("change", onChange);
    observer?.disconnect();
  };
}

export type MotionDurationKey = keyof typeof motionDuration;
export type MotionEasingKey = keyof typeof motionEasing;
export type MotionScaleKey = keyof typeof motionScale;
export type MotionDistanceKey = keyof typeof motionDistance;
export type MotionBlurKey = keyof typeof motionBlur;
export type MotionLoginCodeErrorKey = keyof typeof motionLoginCodeError;
export type MotionMascotElasticKey = keyof typeof motionMascotElastic;
