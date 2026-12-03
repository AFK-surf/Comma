import { expect, it } from "vitest";
import { captionText } from "../captionText";

// Speech models write Chinese with ASCII punctuation; the captions show the full-width marks there and leave numbers,
// addresses and English as they are.

it("turns ASCII punctuation in Chinese full-width and drops the spaces around it", () => {
  expect(
    captionText(
      "我这边看不到你当前位置,现在就帮你查上海明天的天气.上海明天多云转晴,最高 20 度, 早上大概 14 度.出门带件外套?好!"
    )
  ).toBe(
    "我这边看不到你当前位置，现在就帮你查上海明天的天气。上海明天多云转晴，最高 20 度，早上大概 14 度。出门带件外套？好！"
  );
  expect(captionText("注意:明天降温;记得加衣")).toBe("注意：明天降温；记得加衣");
  expect(captionText("好的...我再想想")).toBe("好的……我再想想");
  expect(captionText("嗯?...")).toBe("嗯？……");
  expect(captionText("好,...我再想想")).toBe("好，……我再想想");
  expect(captionText("最高 20,最低 14.今天")).toBe("最高 20，最低 14。今天");
});

it("keeps numbers, addresses and English as they are", () => {
  expect(captionText("一共 1,000 元,约 20.5 度,10:30 出发")).toBe(
    "一共 1,000 元，约 20.5 度，10:30 出发"
  );
  expect(captionText("打开 https://comma.surf 看看")).toBe(
    "打开 https://comma.surf 看看"
  );
  expect(captionText("最新提交是 94a35ed6e, 两个小问题")).toBe(
    "最新提交是 94a35ed6e，两个小问题"
  );
  expect(captionText("Sure, it's sunny. High of 20.")).toBe(
    "Sure, it's sunny. High of 20."
  );
});

it("leaves a number's dot until the next words say what it is", () => {
  // Streaming: `14.` may become `14.5`; only Chinese after it makes it a sentence's end.
  expect(captionText("大概 14.")).toBe("大概 14.");
  expect(captionText("大概 14.5 度")).toBe("大概 14.5 度");
});
