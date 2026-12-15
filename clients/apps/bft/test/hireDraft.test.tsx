import { afterEach, describe, expect, it } from "vitest";
import { parseHireDraft, takeHireDraft } from "../src/operatorModel";

/** A `#hire=` payload as an agent writes it: base64url of UTF-8 JSON. */
const encode = (value: unknown) =>
  Buffer.from(JSON.stringify(value), "utf8").toString("base64url");

const valid = {
  v: 1,
  role_template: "customer_support",
  name: "  客服值班同事 ",
  charter: "在客服群答疑。\n红线：\t不承诺退款。\r\n",
};

afterEach(() => window.history.replaceState(null, "", "/"));

describe("parseHireDraft", () => {
  it("takes role, name and charter, trimmed, with or without a version or padding", () => {
    const draft = {
      template: "customer_support",
      name: "客服值班同事",
      charter: "在客服群答疑。\n红线：\t不承诺退款。",
    };
    expect(parseHireDraft(encode(valid))).toEqual(draft);
    const { v: _version, ...unversioned } = valid;
    expect(parseHireDraft(encode(unversioned))).toEqual(draft);
    // Padded, as Python's urlsafe_b64encode writes it.
    const padded = Buffer.from(JSON.stringify(valid))
      .toString("base64")
      .replace(/\+/g, "-")
      .replace(/\//g, "_");
    expect(padded).toMatch(/=$/);
    expect(parseHireDraft(padded)).toEqual(draft);
  });

  it("drops the whole draft for anything a link may not set", () => {
    for (const extra of [
      { lead_user_id: "usr_1" },
      { mentor_user_id: "usr_2" },
      { plugin_ids: ["plg1_1"] },
      { v: 2 },
    ])
      expect(
        parseHireDraft(encode({ ...valid, ...extra })),
        JSON.stringify(extra)
      ).toBeNull();

    for (const wrong of [
      { role_template: "sales" },
      { role_template: undefined },
      { name: "   " },
      { name: "x".repeat(81) },
      { name: 42 },
      { charter: "" },
      { charter: "字".repeat(683) },
    ])
      expect(
        parseHireDraft(encode({ ...valid, ...wrong })),
        JSON.stringify(wrong)
      ).toBeNull();

    expect(parseHireDraft(encode({ ...valid, name: "字".repeat(80) }))).not.toBeNull();
    // A name counts what a person sees: e and a combining accent are one.
    expect(
      parseHireDraft(encode({ ...valid, name: "e\u0301".repeat(80) }))
    ).not.toBeNull();
    expect(parseHireDraft(encode({ ...valid, name: "e\u0301".repeat(81) }))).toBeNull();
    expect(
      parseHireDraft(encode({ ...valid, charter: "字".repeat(682) }))
    ).not.toBeNull();
  });

  it("drops a draft with a character a person cannot see", () => {
    for (const hidden of [
      "\u202E",
      "\u2066",
      "\u200F",
      "\u200B",
      "\u2060",
      "\uFEFF",
      "\u{E0041}",
      "\u0000",
      "\u001B",
      "\u0085",
    ]) {
      const code = hidden.codePointAt(0)?.toString(16);
      expect(
        parseHireDraft(encode({ ...valid, name: `a${hidden}b` })),
        code
      ).toBeNull();
      expect(
        parseHireDraft(encode({ ...valid, charter: `a${hidden}b` })),
        code
      ).toBeNull();
    }
    expect(parseHireDraft(encode({ ...valid, name: "a\nb" }))).toBeNull();
    expect(parseHireDraft(encode({ ...valid, name: "a\tb" }))).toBeNull();
  });

  it("drops what is not base64url JSON of an object", () => {
    for (const encoded of [
      "",
      "not base64!",
      "e30+",
      Buffer.from("{nope").toString("base64url"),
      encode([valid]),
      encode(null),
      Buffer.from([0x7b, 0x22, 0xff, 0x22, 0x7d]).toString("base64url"),
      "A".repeat(16_385),
    ])
      expect(parseHireDraft(encoded), encoded.slice(0, 20)).toBeNull();
  });
});

describe("takeHireDraft", () => {
  it("takes a draft off the address once, usable or not", () => {
    window.history.replaceState(
      null,
      "",
      `/orgs/acme/projects?x=1#hire=${encode(valid)}`
    );
    expect(takeHireDraft()).toMatchObject({ template: "customer_support" });
    expect(window.location.pathname + window.location.search).toBe(
      "/orgs/acme/projects?x=1"
    );
    expect(window.location.hash).toBe("");
    expect(takeHireDraft()).toBeUndefined();

    window.history.replaceState(null, "", "/orgs/acme/projects#hire=%%%");
    expect(takeHireDraft()).toBeNull();
    expect(window.location.hash).toBe("");

    window.history.replaceState(null, "", "/orgs/acme/projects#other");
    expect(takeHireDraft()).toBeUndefined();
    expect(window.location.hash).toBe("#other");
  });
});
