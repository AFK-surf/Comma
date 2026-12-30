import { expect, it } from "vitest";
import { loopbackAuthorizationPages } from "../subscription-authorization-page";

it("uses the selected language for both kinds of authorization", () => {
  const pages = loopbackAuthorizationPages("comma://authorization/return", "zh-CN");
  expect(pages.subscription.received).toContain('lang="zh-CN"');
  expect(pages.subscription.received).toContain("返回 Comma");
  expect(pages.byok.received).toContain("正在保存 TokenDance 密钥");
  expect(pages.byok.invalid).toContain("此链接已失效");
  expect(loopbackAuthorizationPages().subscription.denied).toContain(
    "Authorization not completed"
  );
});
