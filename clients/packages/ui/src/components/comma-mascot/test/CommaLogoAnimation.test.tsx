import { initializeCommaI18n } from "@comma/i18n";
import { render, screen } from "@comma/test-utils/render";
import { expect, it, onTestFinished } from "vitest";
import { CommaLogoAnimation } from "../CommaLogoAnimation";

it.each([
  ["en", "Animated Comma logo"],
  ["zh-CN", "Comma 动态标志"],
] as const)(
  "names the animated logo in %s and keeps caller labels",
  (locale, label) => {
    initializeCommaI18n([locale]);
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    render(
      <>
        <CommaLogoAnimation />
        <CommaLogoAnimation aria-label="Loading files" />
      </>
    );
    expect(screen.getByRole("img", { name: label })).toBeInTheDocument();
    expect(screen.getByRole("img", { name: "Loading files" })).toBeInTheDocument();
  }
);
