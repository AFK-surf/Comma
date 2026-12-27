import { createContext, useContext, type CSSProperties } from "react";

export type ThemeScopeName = "Light mode" | "Dark mode";

/**
 * What a region that is light or dark on its own puts on its element: the
 * scheme's tokens, native controls and the neutrals' hue. A surface the region
 * opens elsewhere in the document (a menu at the body) wears the same.
 */
export interface ThemeScopeAttributes {
  "data-theme": ThemeScopeName;
  /** Marks the region as one of these: `dark:` styles follow it and not the document (styles.css). */
  "data-theme-scope": ThemeScopeName;
  style: CSSProperties;
}

const ThemeScopeContext = createContext<ThemeScopeAttributes | null>(null);

export const ThemeScopeAttributesProvider = ThemeScopeContext.Provider;

/** The region's own look, or null where the app's applies. */
export function useThemeScopeAttributes(): ThemeScopeAttributes | null {
  return useContext(ThemeScopeContext);
}

type ScopableStyle<State> =
  | CSSProperties
  | ((state: State) => CSSProperties | undefined);

/** `style` over the look of the region a portalled surface was opened from. */
export function themeScopedProps<State>(
  scope: ThemeScopeAttributes | null,
  style: ScopableStyle<State> | undefined
): Partial<Omit<ThemeScopeAttributes, "style">> & { style?: ScopableStyle<State> } {
  if (!scope) return style === undefined ? {} : { style };
  return {
    "data-theme": scope["data-theme"],
    "data-theme-scope": scope["data-theme-scope"],
    style:
      typeof style === "function"
        ? (state: State) => ({ ...scope.style, ...style(state) })
        : { ...scope.style, ...style },
  };
}
