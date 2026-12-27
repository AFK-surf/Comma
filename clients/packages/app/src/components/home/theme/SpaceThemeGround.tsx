import { useEffect, useRef, type ComponentPropsWithRef } from "react";

import { SpaceChromeGround, spaceChromeStyle } from "../../shell/SpaceChrome";
import { resolveThemeScope } from "../../themeScope";
import { spaceChromeOf, type SpaceChromeTokens } from "./spaceThemeMath";

/** All that a theme may set on the chrome: what one does not set is the style sheet's. */
const chromeVars = [
  "--comma-chrome-bg",
  "--comma-chrome-image",
  "--comma-chrome-surface",
  "--comma-chrome-grain",
  "--comma-chrome-ink-primary",
  "--comma-chrome-ink-secondary",
  "--comma-chrome-ink-tertiary",
  "--comma-theme-h",
  "--comma-theme-c",
  "--comma-theme-l",
] as const;

/**
 * Paints a theme on the chrome in `root` as `SpaceChromeProvider` draws it, but
 * outside React: for the frames of a drag (`onPreview`), which never change its
 * mode. Colors only, so no frame of it lays anything out, and what has not
 * changed restyles nothing.
 */
export const paintSpaceChrome = (root: ParentNode, tokens: SpaceChromeTokens) => {
  const look = spaceChromeOf(tokens);
  const style = {
    // Its mode is never `auto`, so the system's appearance has no say.
    ...resolveThemeScope(look, "Light mode").style,
    ...spaceChromeStyle(look),
  } as Partial<Record<(typeof chromeVars)[number], string>>;
  for (const chrome of root.querySelectorAll<HTMLElement>(".comma-chrome"))
    for (const name of chromeVars) {
      const value = style[name] ?? "";
      if (chrome.style.getPropertyValue(name) !== value)
        chrome.style.setProperty(name, value);
    }
};

const GRAIN_SIZE = 512;
let grainTile: Promise<string | null> | undefined;

const drawGrainTile = () =>
  new Promise<string | null>((resolve) => {
    const canvas = document.createElement("canvas");
    canvas.width = GRAIN_SIZE;
    canvas.height = GRAIN_SIZE;
    const context = canvas.getContext("2d");
    if (!context) {
      resolve(null);
      return;
    }
    const image = context.createImageData(GRAIN_SIZE, GRAIN_SIZE);
    let noise = 0x2f6b3a1d;
    for (let at = 0; at < image.data.length; at += 4) {
      noise ^= noise << 13;
      noise ^= noise >>> 17;
      noise ^= noise << 5;
      const pick = noise & 255;
      if (pick >= 110) continue;
      image.data.fill(pick < 40 ? 255 : 0, at, at + 3);
      image.data[at + 3] = 16 + ((((noise >>> 8) & 255) * 28) >> 8);
    }
    context.putImageData(image, 0, 0);
    canvas.toBlob((blob) => resolve(blob && URL.createObjectURL(blob)));
  });

/**
 * The grain, drawn once for the page: the same noise on every client, from one
 * seed. One that could not be drawn is tried again by the next ground.
 */
const loadGrainTile = () =>
  (grainTile ??= drawGrainTile().then((url) => {
    if (!url) grainTile = undefined;
    return url;
  }));

/** The grain on a layer of its own, so that changing its strength repaints nothing. */
function SpaceGrain() {
  const ref = useRef<HTMLSpanElement>(null);
  useEffect(() => {
    let shown = true;
    void loadGrainTile().then((url) => {
      if (shown && url && ref.current)
        ref.current.style.backgroundImage = `url(${url})`;
    });
    return () => {
      shown = false;
    };
  }, []);
  return <span aria-hidden="true" className="comma-space-grain" ref={ref} />;
}

/** The window's ground (`SpaceChromeGround`) with a Space's grain over it. */
export function SpaceThemeGround(props: ComponentPropsWithRef<"div">) {
  return (
    <SpaceChromeGround {...props}>
      <SpaceGrain />
    </SpaceChromeGround>
  );
}
