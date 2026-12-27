import {
  createContext,
  useContext,
  type ComponentPropsWithRef,
  type CSSProperties,
  type ReactNode,
} from "react";
import { cx } from "@comma/ui/components/utils";
import { ThemeScope, type ThemeScopeLook } from "../themeScope";

/** How the window's chrome looks: the ground under the window bar, the icon rail and a page's sidebar. */
export interface SpaceChromeLook extends ThemeScopeLook {
  /** The ground's colour; the scheme's own window ground without it. */
  background?: string | undefined;
  /** What lies over that colour, as CSS background layers: a gradient. */
  backgroundImage?: string | undefined;
  /** A card on the chrome; a step off `background` without it. */
  surface?: string | undefined;
  /** The opacity of the grain over the ground, where one is drawn (`SpaceThemeGround`). */
  grain?: number | undefined;
  /**
   * How much of the ink (0 to 1: black in the light scheme, white in the dark one) the words and icons take, where the
   * plain ground's shares do not read on this one. Measure on the least favourable stop with a selected row's tint
   * over it: 7:1 for `primary`, 4.5:1 for the others.
   */
  ink?: { primary: number; secondary: number; tertiary: number } | undefined;
}

/** Follows the system, never the app's own scheme. */
const systemLook: SpaceChromeLook = { mode: "auto" };

const SpaceChromeContext = createContext<SpaceChromeLook>(systemLook);

/** Gives the chrome the look of the Space the app shows. The page's own surface keeps the app's scheme. */
export const SpaceChromeProvider = SpaceChromeContext.Provider;

/** What the chrome's style sheet (`shell.css`) reads of a look. */
export function spaceChromeStyle(look: SpaceChromeLook): CSSProperties {
  return {
    ...(look.background ? { "--comma-chrome-bg": look.background } : {}),
    ...(look.backgroundImage ? { "--comma-chrome-image": look.backgroundImage } : {}),
    ...(look.surface ? { "--comma-chrome-surface": look.surface } : {}),
    ...(look.grain ? { "--comma-chrome-grain": String(look.grain) } : {}),
    ...(look.ink
      ? {
          "--comma-chrome-ink-primary": `${look.ink.primary * 100}%`,
          "--comma-chrome-ink-secondary": `${look.ink.secondary * 100}%`,
          "--comma-chrome-ink-tertiary": `${look.ink.tertiary * 100}%`,
        }
      : {}),
  } as CSSProperties;
}

/** A region that stands on the chrome's ground: the window bar, the icon rail, a page's sidebar. */
export function SpaceChrome({
  children,
  className,
  style,
  ...props
}: Omit<ComponentPropsWithRef<"div">, "children"> & { children?: ReactNode }) {
  const look = useContext(SpaceChromeContext);
  return (
    <ThemeScope
      {...props}
      className={cx("comma-chrome", className)}
      hue={look.hue}
      mode={look.mode}
      style={{ ...spaceChromeStyle(look), ...style }}
    >
      {children}
    </ThemeScope>
  );
}

/** The one ground the whole window stands on; nothing else on the chrome paints one. */
export function SpaceChromeGround(props: ComponentPropsWithRef<"div">) {
  return (
    <SpaceChrome
      {...props}
      aria-hidden="true"
      className="comma-chrome-ground"
      data-testid="comma-chrome-ground"
    />
  );
}
