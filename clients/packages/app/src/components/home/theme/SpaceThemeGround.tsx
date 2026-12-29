import { useEffect, useRef, type ComponentPropsWithRef } from "react";

import { SpaceChromeGround, spaceChromeVars } from "../../shell/SpaceChrome";
import { spaceChromeOf, type SpaceChromeTokens } from "./spaceThemeMath";

/**
 * Paints a theme where a look is written (`SpaceChromeFrame`, or a `SpaceChrome`
 * under a provider of its own) as React writes it there, but outside React: for
 * the frames of a drag (`onPreview`), which never change its mode. The chrome in
 * it inherits it, so none is looked for. Colors only, so no frame of it lays
 * anything out, and what has not changed restyles nothing.
 */
export const paintSpaceChrome = (root: HTMLElement, tokens: SpaceChromeTokens) => {
  // Its mode is never `auto`, so the system's appearance has no say.
  const vars = spaceChromeVars(spaceChromeOf(tokens), "Light mode");
  for (const [name, value] of Object.entries(vars))
    if (root.style.getPropertyValue(name) !== value)
      root.style.setProperty(name, value);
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
export function SpaceGrain() {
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

/** The window's ground (`SpaceChromeGround`) with a Space's grain over it, and `children` over both. */
export function SpaceThemeGround({ children, ...props }: ComponentPropsWithRef<"div">) {
  return (
    <SpaceChromeGround {...props}>
      <SpaceGrain />
      {children}
    </SpaceChromeGround>
  );
}
