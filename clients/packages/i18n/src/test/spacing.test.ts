import { expect, it } from "vitest";
import { messages, spacedMessage } from "../index";

const title = (device: string, locale: "en" | "zh-CN") =>
  spacedMessage(
    (values: { device: string }) =>
      messages.ui_local_cli_sheet_title_device(values, { locale }),
    { device }
  );

it("spaces a value from Chinese words only where Han meets a Latin letter or digit, and leaves the value as written", () => {
  expect(title("陈琳的 MacBook Pro", "zh-CN")).toBe("在陈琳的 MacBook Pro 上运行");
  expect(title("Lin’s MacBook Pro", "zh-CN")).toBe("在 Lin’s MacBook Pro 上运行");
  // As macOS names a Chinese user's Mac: its own words are not respaced.
  expect(title("陈琳的MacBook Air 2", "zh-CN")).toBe("在陈琳的MacBook Air 2 上运行");
  expect(title("Lin’s MacBook Pro", "en")).toBe("Run on Lin’s MacBook Pro");
});
