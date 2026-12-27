import "@comma/app/styles.css";
import { Dialog } from "@comma/ui/components/dialog";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { cleanup, render, screen } from "@comma/test-utils/render";
import { Button as AriaButton } from "react-aria-components";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { useCommaUiThemeName } from "../components/commaUiTheme";
import { resolveThemeScope, ThemeScope } from "../components/themeScope";

const colorOf = (testId: string) =>
  getComputedStyle(screen.getByTestId(testId)).backgroundColor;

const SchemeProbe = ({ id }: { id: string }) => (
  <output data-testid={`scheme-${id}`}>{useCommaUiThemeName()}</output>
);

/** One swatch by token, one whose `dark:` style replaces it. */
const Swatches = ({ id }: { id: string }) => (
  <>
    <span className="bg-primary" data-testid={`token-${id}`} />
    <span className="bg-white dark:bg-black" data-testid={`variant-${id}`} />
    <SchemeProbe id={id} />
  </>
);

afterEach(() => {
  cleanup();
  delete document.documentElement.dataset.theme;
});

describe("ThemeScope", () => {
  it.each([
    { app: "Dark mode", region: "light" },
    { app: "Light mode", region: "dark" },
  ] as const)(
    "draws a $region region as itself inside an app in $app",
    async ({ app, region }) => {
      await page.viewport(480, 360);
      document.documentElement.dataset.theme = app;
      const other = region === "light" ? "Light mode" : "Dark mode";
      render(
        <>
          <Swatches id="app" />
          <div {...resolveThemeScope({ mode: region }, app)}>
            <span className="bg-primary" data-testid="token-expected" />
          </div>
          <ThemeScope mode={region}>
            <Swatches id="region" />
            <MenuTrigger>
              <AriaButton>Open</AriaButton>
              <MenuPopover>
                <Menu aria-label="Region menu">
                  <MenuItem id="one">One</MenuItem>
                </Menu>
              </MenuPopover>
            </MenuTrigger>
          </ThemeScope>
        </>
      );

      expect(colorOf("token-region")).toBe(colorOf("token-expected"));
      expect(colorOf("token-region")).not.toBe(colorOf("token-app"));
      expect(colorOf("variant-region")).not.toBe(colorOf("variant-app"));
      expect(screen.getByTestId("scheme-region")).toHaveTextContent(other);

      await userEvent.click(page.getByRole("button", { name: "Open" }));
      const menu = page.getByRole("menu").element();
      expect(getComputedStyle(menu).colorScheme).toBe(region);
    }
  );

  it("keeps Comma's own greys inside an app in another theme, unless it is given a hue", () => {
    const root = document.documentElement;
    root.dataset.theme = "Light mode";
    render(
      <>
        <ThemeScope mode="dark">
          <span className="bg-primary" data-testid="token-own" />
        </ThemeScope>
        <ThemeScope hue={{ c: 0.08, h: 20, l: 0.5 }} mode="dark">
          <span className="bg-primary" data-testid="token-hued" />
        </ThemeScope>
      </>
    );
    const own = colorOf("token-own");
    const hued = colorOf("token-hued");
    expect(hued).not.toBe(own);
    try {
      root.style.setProperty("--comma-theme-h", "145deg");
      root.style.setProperty("--comma-theme-c", "0.08");
      root.style.setProperty("--comma-theme-l", "0.62");
      expect(colorOf("token-own")).toBe(own);
      expect(colorOf("token-hued")).toBe(hued);
    } finally {
      for (const name of ["h", "c", "l"])
        root.style.removeProperty(`--comma-theme-${name}`);
    }
  });

  it("draws a dark region held by a light one as dark", () => {
    document.documentElement.dataset.theme = "Dark mode";
    render(
      <>
        <Swatches id="app" />
        <ThemeScope mode="light">
          <Swatches id="light" />
          <ThemeScope mode="dark">
            <Swatches id="dark" />
          </ThemeScope>
        </ThemeScope>
      </>
    );

    expect(colorOf("variant-light")).not.toBe(colorOf("variant-app"));
    expect(colorOf("variant-dark")).toBe(colorOf("variant-app"));
    expect(screen.getByTestId("scheme-dark")).toHaveTextContent("Dark mode");
  });

  it("opens a dialog in the app's scheme from a region of the other", () => {
    document.documentElement.dataset.theme = "Light mode";
    render(
      <>
        <Swatches id="app" />
        <ThemeScope mode="dark">
          <Dialog defaultOpen title="Rename">
            <Swatches id="dialog" />
          </Dialog>
        </ThemeScope>
      </>
    );

    expect(colorOf("token-dialog")).toBe(colorOf("token-app"));
    expect(screen.getByTestId("scheme-dialog")).toHaveTextContent("Light mode");
  });

  it("follows the system, not the app, when the region leaves it open", () => {
    expect(resolveThemeScope({ mode: "auto" }, "Dark mode")["data-theme"]).toBe(
      "Dark mode"
    );
    expect(resolveThemeScope({ mode: "auto" }, "Light mode")["data-theme"]).toBe(
      "Light mode"
    );
  });
});
