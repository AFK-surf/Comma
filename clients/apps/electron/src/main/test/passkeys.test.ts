import { describe, expect, it } from "vitest";
import { HybridPasskeys } from "../modules/browser-sidebar/hybrid";
import { BrowserTabPasskeys } from "../modules/browser-sidebar/passkeys";

describe("browser tab passkeys", () => {
  it("logs where a page's options failed, without their values", async () => {
    const warnings: string[] = [];
    const phone = new HybridPasskeys({
      scanner: { scan: () => {} },
      logger: { info: () => {}, warn: (line) => warnings.push(line) },
    });
    const secret = "c2VjcmV0LWNyZWRlbnRpYWwtaWQ";
    const events: unknown[] = [
      {
        type: "request",
        document: "doc-1",
        origin: "https://login.example.com",
        id: 1,
        securityKey: false,
        request: {
          kind: "get",
          options: {
            challenge: "!".repeat(32),
            allowCredentials: [{ id: secret, transports: ["hybrid", 7] }],
          },
        },
      },
    ];
    const settled: string[] = [];
    const answered = Promise.withResolvers<void>();
    const tab = new BrowserTabPasskeys({
      page: {
        origin: () => "https://login.example.com",
        isDestroyed: () => false,
        execute: async (source) => {
          if (source.includes(".settle(")) {
            settled.push(source);
            answered.resolve();
          }
          return source.includes(".next()") ? events.shift() : undefined;
        },
      },
      phone,
      canPrompt: () => true,
      onPromptChanged: () => {},
    });

    tab.documentChanged();
    await answered.promise;
    expect(warnings).toEqual([
      "[browser-passkeys] refused a request: invalid options (options.challenge:invalid_format, options.allowCredentials.0.transports.1:invalid_type)",
    ]);
    expect(warnings.join("")).not.toContain(secret);
    expect(settled[0]).toContain("NotAllowedError");
    tab.dispose();
  });
});
