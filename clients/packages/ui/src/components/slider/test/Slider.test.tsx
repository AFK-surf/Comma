import { initializeCommaI18n } from "@comma/i18n";
import { render, screen } from "@comma/test-utils/render";
import { expect, it, onTestFinished } from "vitest";
import { Slider } from "../Slider";

it.each(["en", "zh-CN"] as const)(
  "names single and range slider thumbs in %s",
  (locale) => {
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    initializeCommaI18n([locale]);
    const zh = locale === "zh-CN";
    render(
      <>
        <Slider />
        <Slider ariaLabel="Exposure" />
        <Slider range />
      </>
    );
    for (const name of [
      zh ? "滑块值" : "Slider value",
      "Exposure",
      zh ? "最小值" : "Minimum value",
      zh ? "最大值" : "Maximum value",
    ]) {
      expect(screen.getByRole("slider", { name })).toBeInTheDocument();
    }
  }
);
