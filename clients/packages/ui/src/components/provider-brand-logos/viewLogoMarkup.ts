import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { viewBrandLogos } from "./viewBrandLogos";

/**
 * Each view logo as static SVG by its name. An id a logo gives its gradient is
 * named after the logo: all of them can stand in one document.
 */
export const viewLogoMarkup = (): Record<string, string> =>
  Object.fromEntries(
    Object.entries(viewBrandLogos).map(([name, Logo]) => {
      let svg = renderToStaticMarkup(createElement(Logo, {}));
      const ids = [...svg.matchAll(/ id="([^"]+)"/g)].map((match) => match[1]!);
      for (const [n, id] of ids.entries())
        svg = svg
          .replaceAll(`"${id}"`, `"view-${name}-${n}"`)
          .replaceAll(`#${id})`, `#view-${name}-${n})`)
          .replaceAll(`"#${id}"`, `"#view-${name}-${n}"`);
      return [name, svg];
    })
  );
