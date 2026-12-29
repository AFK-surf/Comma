import {
  createContext,
  useContext,
  useMemo,
  type ComponentPropsWithRef,
  type CSSProperties,
  type ReactNode,
} from "react";
import { cx } from "@comma/ui/components/utils";
import { useCommaSystemTheme } from "../commaAppearance";
import type { CommaUiThemeName } from "../commaUiTheme";
import { resolveThemeScope, ThemeScope, type ThemeScopeLook } from "../themeScope";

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

const SpaceChromeContext = createContext<{
  readonly look: SpaceChromeLook;
  /** What stands around the chrome has it written already (`SpaceChromeFrame`). */
  readonly written: boolean;
}>({ look: systemLook, written: false });

/** Gives the chrome the look of the Space the app shows. The page's own surface keeps the app's scheme. */
export function SpaceChromeProvider({
  children,
  value: look,
}: {
  children: ReactNode;
  value: SpaceChromeLook;
}) {
  const context = useMemo(() => ({ look, written: false }), [look]);
  return <SpaceChromeContext value={context}>{children}</SpaceChromeContext>;
}

/** The look of the Space what asks stands in. */
export const useSpaceChromeLook = () => useContext(SpaceChromeContext).look;

const share = (part: number | undefined) =>
  part === undefined ? undefined : `${part * 100}%`;

/** The colours of a look, by the names the chrome's style sheet (`shell.css`) reads them. */
export function spaceChromeVars(look: SpaceChromeLook, systemTheme: CommaUiThemeName) {
  const scope = resolveThemeScope(look, systemTheme).style as Record<string, string>;
  const vars = {
    "--comma-space-h": scope["--comma-theme-h"],
    "--comma-space-c": scope["--comma-theme-c"],
    "--comma-space-l": scope["--comma-theme-l"],
    "--comma-space-bg": look.background,
    "--comma-space-image": look.backgroundImage,
    "--comma-space-surface": look.surface,
    "--comma-space-grain": look.grain ? String(look.grain) : undefined,
    "--comma-space-ink-primary": share(look.ink?.primary),
    "--comma-space-ink-secondary": share(look.ink?.secondary),
    "--comma-space-ink-tertiary": share(look.ink?.tertiary),
  };
  // Every one of them: what a look leaves to the style sheet is not a look's around it.
  return Object.fromEntries(
    Object.entries(vars).map(([name, value]) => [name, value ?? "initial"])
  );
}

/** What the window's chrome stands in: the look is written here, once, and reaches all of it by inheritance. */
export function SpaceChromeFrame({
  children,
  enabled = true,
  style,
  ...props
}: ComponentPropsWithRef<"main"> & {
  /** Off, it is a plain element: what is in it stays mounted while the shell around it changes. */
  enabled?: boolean;
}) {
  const { look } = useContext(SpaceChromeContext);
  const systemTheme = useCommaSystemTheme();
  const context = useMemo(() => ({ look, written: enabled }), [enabled, look]);
  return (
    <SpaceChromeContext value={context}>
      <main
        {...props}
        style={
          enabled
            ? { ...(spaceChromeVars(look, systemTheme) as CSSProperties), ...style }
            : style
        }
      >
        {children}
      </main>
    </SpaceChromeContext>
  );
}

/** The neutrals of what the look is written on, wherever that is. */
const inheritedNeutrals = {
  "--comma-theme-h": "var(--comma-space-h)",
  "--comma-theme-c": "var(--comma-space-c)",
  "--comma-theme-l": "var(--comma-space-l)",
} as CSSProperties;

/** A region that stands on the chrome's ground: the window bar, the icon rail, a page's sidebar. */
export function SpaceChrome({
  children,
  className,
  style,
  ...props
}: Omit<ComponentPropsWithRef<"div">, "children"> & { children?: ReactNode }) {
  const { look, written } = useContext(SpaceChromeContext);
  const systemTheme = useCommaSystemTheme();
  return (
    <ThemeScope
      {...props}
      className={cx("comma-chrome", className)}
      hue={look.hue}
      mode={look.mode}
      style={{
        ...(written ? {} : spaceChromeVars(look, systemTheme)),
        ...inheritedNeutrals,
        ...style,
      }}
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
