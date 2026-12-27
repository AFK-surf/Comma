import {
  ThemeScopeAttributesProvider,
  type ThemeScopeAttributes,
} from "@comma/ui/components/theme-scope";
import {
  useMemo,
  type ComponentPropsWithRef,
  type CSSProperties,
  type ReactNode,
} from "react";
import { resolveCommaThemeSeed, useCommaSystemTheme } from "./commaAppearance";
import type { CommaUiThemeName } from "./commaUiTheme";

/** A region's own look. `auto` follows the system, never the app's own scheme. */
export interface ThemeScopeLook {
  mode: "auto" | "light" | "dark";
  /** What the neutrals are drawn with: hue (degrees), chroma gain, lightness. Comma's default greys without it. */
  hue?: { h: number; c: number; l: number } | undefined;
}

export function resolveThemeScope(
  look: ThemeScopeLook,
  systemTheme: CommaUiThemeName
): ThemeScopeAttributes {
  const name: CommaUiThemeName =
    look.mode === "auto"
      ? systemTheme
      : look.mode === "dark"
        ? "Dark mode"
        : "Light mode";
  const dark = name === "Dark mode";
  const seed = resolveCommaThemeSeed(dark ? "dark" : "default", name, 0);
  // Always its own: the app's root carries the theme the reader picked for the app.
  const { h, c, l } = look.hue ?? {
    h: seed.hueDeg,
    c: seed.chroma,
    l: seed.lightness,
  };
  return {
    "data-theme": name,
    "data-theme-scope": name,
    style: {
      colorScheme: dark ? "dark" : "light",
      "--comma-theme-h": `${h}deg`,
      "--comma-theme-c": String(c),
      "--comma-theme-l": String(l),
    } as CSSProperties,
  };
}

/**
 * A region that is light or dark on its own, whatever the app's scheme is:
 * its tokens, native controls, `dark:` styles, what reads the scheme in
 * script, and the menus and tooltips opened from it.
 */
export function ThemeScope({
  children,
  hue,
  mode,
  style,
  ...props
}: Omit<ComponentPropsWithRef<"div">, "children"> &
  ThemeScopeLook & { children?: ReactNode }) {
  const systemTheme = useCommaSystemTheme();
  const { h, c, l } = hue ?? {};
  const scope = useMemo(
    () =>
      resolveThemeScope(
        {
          mode,
          hue:
            h === undefined || c === undefined || l === undefined
              ? undefined
              : { h, c, l },
        },
        systemTheme
      ),
    [c, h, l, mode, systemTheme]
  );
  return (
    <ThemeScopeAttributesProvider value={scope}>
      <div
        {...props}
        data-theme={scope["data-theme"]}
        data-theme-scope={scope["data-theme-scope"]}
        style={{ color: "var(--color-text-primary)", ...scope.style, ...style }}
      >
        {children}
      </div>
    </ThemeScopeAttributesProvider>
  );
}
