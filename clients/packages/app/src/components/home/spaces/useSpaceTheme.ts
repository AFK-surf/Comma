import { useCallback } from "react";
import { useCommaSystemTheme } from "../../commaAppearance";
import type { SpaceChromeLook } from "../../shell/SpaceChrome";
import {
  deriveSpaceChromeTokens,
  plainSpaceTheme,
  spaceChromeOf,
  type SpaceAppearance,
  type SpaceTheme,
} from "../theme/spaceThemeMath";
import type { HomeSpaceRecord } from "./homeLayoutModel";

/**
 * The theme a Space is seen in. One without its own, the first as any other, is
 * in the plain one, just as if it had been chosen: a Space follows the system,
 * never the scheme the reader has the app in.
 */
export const themeOf = (
  space: Pick<HomeSpaceRecord, "theme"> | undefined
): SpaceTheme => space?.theme ?? plainSpaceTheme;

/** What `auto` follows: the system, never the app's own scheme. */
export const useSystemAppearance = (): SpaceAppearance =>
  useCommaSystemTheme() === "Dark mode" ? "dark" : "light";

const looks = {
  light: new WeakMap<SpaceTheme, SpaceChromeLook>(),
  dark: new WeakMap<SpaceTheme, SpaceChromeLook>(),
};

/** What the window's chrome looks like in a theme: the same object for the same theme. */
export function useSpaceLook(): (theme: SpaceTheme) => SpaceChromeLook {
  const system = useSystemAppearance();
  return useCallback(
    (theme) => {
      const known = looks[system].get(theme);
      if (known) return known;
      const look = spaceChromeOf(deriveSpaceChromeTokens(theme, system));
      looks[system].set(theme, look);
      return look;
    },
    [system]
  );
}
