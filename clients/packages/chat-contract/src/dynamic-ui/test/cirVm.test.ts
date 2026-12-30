import { describe, expect, it } from "vitest";
import vectors from "../conformance/cir-v1-vectors.json";
import {
  CIR_FORMAT,
  CIR_MAX_FUEL,
  CIR_VERSION,
  isSafeCirMediaSrc,
  validateCirPayload,
  type CirExpr,
  type CirHandler,
  type CirPayload,
  type CirState,
  type CirValue,
} from "../cir";
import {
  evalCirExpr,
  initCirState,
  persistableCirState,
  runCirHandler,
} from "../cirVm";
import { dynamicUiLevel, showsDynamicUiVersion } from "../level";
import { v5ToCir } from "../v5ToCir";
import type { DeclarativeUiPayload, ViewSize } from "../viewTree";

function basePayload(overrides: Partial<CirPayload> = {}): CirPayload {
  return {
    version: CIR_VERSION,
    format: CIR_FORMAT,
    summary: "test",
    consts: [],
    data: {},
    state: {},
    exprs: [],
    handlers: [],
    nodes: [{ type: "Text", props: { text: "ok" } }],
    root: 0,
    ...overrides,
  };
}

describe("CIR v1 golden conformance vectors", () => {
  it("keeps dynamicUiLevel at 5 while decoding CIR v1 locally", () => {
    expect(dynamicUiLevel).toBe(5);
    expect(showsDynamicUiVersion(5)).toBe(true);
    expect(showsDynamicUiVersion(6)).toBe(false);
  });

  it("contains at least 60 conformance vectors", () => {
    const total =
      vectors.exprVectors.length +
      vectors.handlerVectors.length +
      vectors.v5ToCirVectors.length;
    expect(total).toBeGreaterThanOrEqual(60);
  });

  for (const vec of vectors.exprVectors) {
    it(`expr: ${vec.id}`, () => {
      const payload = basePayload({
        consts: (vec.consts ?? []) as CirValue[],
        data: (vec.data ?? {}) as Record<string, CirValue>,
        exprs: (vec.exprs ?? []) as CirExpr[],
      });
      const env = {
        size: (vec.size ?? "chat") as ViewSize,
        now: typeof vec.now === "number" ? vec.now : vectors.nowMs,
        state: (vec.state ?? {}) as CirState,
        item: (vec.item ?? null) as CirValue,
        index: vec.index ?? 0,
      };
      const target = vec.exprId !== undefined ? vec.exprId : (vec.expr as CirExpr);
      const res = evalCirExpr(payload, target, env, vec.maxFuel ?? CIR_MAX_FUEL);
      expect(res.value).toEqual(vec.expect);
      expect(res.exhausted).toBe(Boolean(vec.expectExhausted));
    });
  }

  for (const vec of vectors.handlerVectors) {
    it(`handler: ${vec.id}`, () => {
      const payload = basePayload({
        consts: (vec.consts ?? []) as CirValue[],
        exprs: (vec.exprs ?? []) as CirExpr[],
        handlers: [vec.handler as CirHandler],
      });
      const res = runCirHandler(payload, 0, {
        size: "chat",
        now: vectors.nowMs,
        state: vec.state as CirState,
      });
      expect(res.stateChanged).toBe(vec.expectChanged);
      expect(res.nextState).toEqual(vec.expectState);
      if (vec.expectCopied !== undefined) expect(res.copied).toBe(vec.expectCopied);
      if (vec.expectRequest !== undefined) expect(res.request).toBe(vec.expectRequest);
    });
  }

  for (const vec of vectors.v5ToCirVectors) {
    it(`v5ToCir: ${vec.id}`, () => {
      const cir = v5ToCir(vec.v5 as DeclarativeUiPayload);
      expect(validateCirPayload(cir)).toEqual({ ok: true, nodeCount: 3 });
      const root = cir.nodes[cir.root]!;
      expect(root.type).toBe(vec.expectRootType);
      const state = initCirState(cir);
      const env = {
        size: vec.size as ViewSize,
        now: vectors.nowMs,
        state,
      };
      const textNode = cir.nodes[root.children![0]!]!;
      const whenRes = evalCirExpr(cir, textNode.when!, env);
      expect(whenRes.value).toBe(vec.expectWhenTrue);
      const textProp = textNode.props!.text as { $expr: number };
      expect(evalCirExpr(cir, textProp.$expr, env).value).toBe(vec.expectTotalText);
      const btnNode = cir.nodes[root.children![1]!]!;
      const out = runCirHandler(cir, btnNode.onPress!, env);
      expect(out.nextState.days).toBe(vec.expectDaysAfterInc);
    });
  }
});

describe("CIR v1 static validator & security guards", () => {
  it("rejects cyclic expr refs", () => {
    const p = basePayload({ exprs: [["ref", 0]] });
    expect(validateCirPayload(p).ok).toBe(false);
  });

  it("rejects forbidden state keys and unsafe SVG shapes", () => {
    const badState = basePayload({
      state: { constructor: { type: "string" as const, init: "" } },
    });
    expect(validateCirPayload(badState).ok).toBe(false);

    const badSvg = basePayload({
      nodes: [
        {
          type: "Svg",
          props: {
            viewBox: "0 0 24 24",
            shapes: [
              { type: "Path", d: "M0 0 L10 10", fill: "url(https://evil.test)" },
            ],
          },
        },
      ],
    });
    expect(validateCirPayload(badSvg).ok).toBe(false);
  });

  it("respects persist: false in initCirState and persistableCirState", () => {
    const p = basePayload({
      state: {
        q: { type: "string", init: "", persist: false },
        tab: { type: "string", init: "a", persist: true },
      },
    });
    const st = initCirState(p, { q: "leaked", tab: "b" });
    expect(st).toEqual({ q: "", tab: "b" });
    expect(persistableCirState(p, { q: "typed", tab: "b" })).toEqual({ tab: "b" });
  });

  it("caps array iteration at 256 items", () => {
    const big = Array.from({ length: 400 }, () => 1);
    const p = basePayload({ data: { big } });
    const res = evalCirExpr(p, ["sum", ["data", "big"]], {
      size: "chat",
      now: vectors.nowMs,
      state: {},
    });
    expect(res.value).toBe(256);
    expect(res.exhausted).toBe(false);
  });

  it("R4: rejects top-level Diff beforeNode/afterNode, defaults missing v5 summary, preserves scalar type change, and caps toggle/inc/copy", () => {
    const badTopDiff = basePayload({
      nodes: [
        { type: "Diff", props: { mode: "swipe" }, beforeNode: 1 } as never,
        { type: "Text", props: { text: "a" } },
      ],
    });
    expect(validateCirPayload(badTopDiff).ok).toBe(false);

    // v5 missing summary defaults to ""; undeclared {choice} interpolates to "0" (legacy v5 semantics)
    const cirNoSum = v5ToCir({
      version: 5,
      view: { type: "text", text: "Hi {choice}" },
    } as never);
    expect(cirNoSum.summary).toBe("");
    expect(validateCirPayload(cirNoSum).ok).toBe(true);
    const tNode = cirNoSum.nodes[cirNoSum.root]!;
    const tExpr = (tNode.props!.text as { $expr: number }).$expr;
    const tRes = evalCirExpr(cirNoSum, tExpr, {
      size: "chat",
      now: vectors.nowMs,
      state: initCirState(cirNoSum),
    });
    expect(tRes.value).toBe("Hi 0");

    // v5 declared key with explicit null interpolates to "" (not "0")
    const cirNullKey = v5ToCir({
      version: 5,
      summary: "null key",
      state: { choice: null },
      view: { type: "text", text: "Hi {choice}" },
    });
    const tnNull = cirNullKey.nodes[cirNullKey.root]!;
    const teNull = (tnNull.props!.text as { $expr: number }).$expr;
    expect(
      evalCirExpr(cirNullKey, teNull, {
        size: "chat",
        now: vectors.nowMs,
        state: initCirState(cirNullKey),
      }).value
    ).toBe("Hi ");

    // v5 {$state} keeps declared keys even after being cleared to null
    const cirStateDump = v5ToCir({
      version: 5,
      summary: "dump",
      state: { checked: 0 },
      view: {
        type: "button",
        label: "Send",
        action: { request: "State={$state}" },
      },
    });
    const btnNode = cirStateDump.nodes[cirStateDump.root]!;
    const reqOut = runCirHandler(cirStateDump, btnNode.onPress!, {
      size: "chat",
      now: vectors.nowMs,
      state: { checked: null },
    });
    expect(reqOut.request).toBe("State=checked:");

    // v5 checked: 0 -> true survives save + restore
    const cirScalar = v5ToCir({
      version: 5,
      summary: "s",
      state: { checked: 0 },
      view: { type: "toggle", label: "Check", bind: "checked" },
    });
    expect(initCirState(cirScalar, { checked: true }).checked).toBe(true);

    // copy truncates by Unicode code points (4000 emoji)
    const bigEmoji = "😸".repeat(4010);
    const pEmoji = basePayload({
      consts: [bigEmoji],
      exprs: [["const", 0]],
      handlers: [[["copy", 0]]],
    });
    const out = runCirHandler(pEmoji, 0, {
      size: "chat",
      now: vectors.nowMs,
      state: {},
    });
    expect(Array.from(out.copied ?? "")).toHaveLength(4000);
  });

  it("R6: v5 runtime key existence survives write -> clear to null -> reopen -> submit", () => {
    const cir = v5ToCir({
      version: 5,
      summary: "dynamic null",
      state: {},
      view: {
        type: "stack",
        children: [
          { type: "text", text: "Hi {checked}" },
          { type: "button", label: "Set", action: { set: { checked: true } } },
          { type: "button", label: "Clear", action: { set: { checked: null } } },
          { type: "button", label: "Send", action: { request: "{$state}" } },
        ],
      },
    });
    expect(validateCirPayload(cir).ok).toBe(true);
    const root = cir.nodes[cir.root]!;
    const textNode = cir.nodes[root.children![0]!]!;
    const textExpr = (textNode.props!.text as { $expr: number }).$expr;
    const setBtn = cir.nodes[root.children![1]!]!;
    const clearBtn = cir.nodes[root.children![2]!]!;
    const sendBtn = cir.nodes[root.children![3]!]!;

    const evalText = (state: CirState) =>
      evalCirExpr(cir, textExpr, { size: "chat", now: vectors.nowMs, state }).value;
    const runBtn = (btn: typeof setBtn, state: CirState) =>
      runCirHandler(cir, btn.onPress!, { size: "chat", now: vectors.nowMs, state });

    // 1. Initially absent: {checked} -> "0", {$state} -> empty (no request)
    const s0 = initCirState(cir);
    expect(evalText(s0)).toBe("Hi 0");
    expect(runBtn(sendBtn, s0).request).toBeUndefined();

    // 2. Write checked = true
    const r1 = runBtn(setBtn, s0);
    expect(r1.stateChanged).toBe(true);
    expect(evalText(r1.nextState)).toBe("Hi true");
    expect(runBtn(sendBtn, r1.nextState).request).toBe("checked: true");

    // 3. Clear checked = null (key still exists at runtime)
    const r2 = runBtn(clearBtn, r1.nextState);
    expect(r2.stateChanged).toBe(true);
    expect(evalText(r2.nextState)).toBe("Hi ");
    expect(runBtn(sendBtn, r2.nextState).request).toBe("checked:");

    // 4. Persist & reopen with saved state
    const saved = persistableCirState(cir, r2.nextState);
    const reopened = initCirState(cir, saved);
    expect(evalText(reopened)).toBe("Hi ");
    expect(runBtn(sendBtn, reopened).request).toBe("checked:");
  });

  it("compiles every template of an older card, in tables, ranges, shares and faces too", () => {
    const cir = v5ToCir({
      version: 5,
      summary: "Every part",
      state: { n: 7 },
      view: {
        type: "surface",
        title: "T {n}",
        source: "S {n}",
        people: ["P {n}"],
        children: [
          {
            type: "table",
            columns: ["C {n}"],
            rows: [["R {n}"], [{ text: "O {n}", badge: "B {n}" }]],
          },
          { type: "kv", items: [{ label: "L {n}", value: "V {n}", badge: "K {n}" }] },
          { type: "gauge", value: 3, ends: ["E {n}", "F {n}"] },
          {
            type: "progress",
            segments: [{ label: "G {n}", value: 1, valueText: "H {n}" }],
          },
          {
            type: "range_bar",
            min: 0,
            max: 9,
            ranges: [{ label: "I {n}", start: 1, end: 2 }],
          },
          { type: "list", items: [{ title: "J {n}", people: ["M {n}"] }] },
        ],
      },
    });
    expect(validateCirPayload(cir).ok).toBe(true);
    const env = { size: "chat" as const, now: vectors.nowMs, state: initCirState(cir) };
    const said: string[] = [];
    const walk = (value: unknown): void => {
      if (typeof value === "string") said.push(value);
      else if (Array.isArray(value)) value.forEach(walk);
      else if (value !== null && typeof value === "object") {
        if ("$expr" in value)
          walk(evalCirExpr(cir, (value as { $expr: number }).$expr, env).value);
        else Object.values(value).forEach(walk);
      }
    };
    cir.nodes.forEach((node) => walk(node.props));
    for (const part of "TSPCROBLVKEFGHIJM") expect(said).toContain(`${part} 7`);
  });

  it("allows signed /v1/comma/cas/ui/ media paths and rejects query/traversal/double-colon", () => {
    expect(
      isSafeCirMediaSrc(
        "/v1/comma/cas/ui/v1.0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.png.1799000000.sig_abc-123"
      )
    ).toBe(true);
    expect(
      isSafeCirMediaSrc(
        "cas:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.png"
      )
    ).toBe(true);
    expect(isSafeCirMediaSrc("/v1/comma/cas/ui/v1.abc.png?sig=1")).toBe(false);
    expect(isSafeCirMediaSrc("/v1/comma/cas/ui/../secret.png")).toBe(false);
    expect(isSafeCirMediaSrc("cas:abc:def")).toBe(false);
    expect(isSafeCirMediaSrc("/v1/comma/cas/ui/")).toBe(false);
  });

  it("R3: statically validates people[].src and keeps v5 people[].src literal without template interpolation", () => {
    const validCas =
      "/v1/comma/cas/ui/v1.0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.png.1799000000.sig_abc-123";
    const okPayload: CirPayload = {
      version: CIR_VERSION,
      format: CIR_FORMAT,
      summary: "Safe people src",
      consts: [],
      data: {},
      state: {},
      exprs: [],
      handlers: [],
      nodes: [
        {
          type: "Surface",
          props: {
            title: "Team",
            people: [{ name: "Lin", src: validCas }],
          },
          children: [1],
        },
        {
          type: "Item",
          props: {
            title: "Task",
            people: [{ name: "Mei", src: "https://example.com/mei.png" }],
          },
        },
      ],
      root: 0,
    };
    expect(validateCirPayload(okPayload).ok).toBe(true);

    for (const badSrc of [
      "javascript:alert(1)",
      "data:image/svg+xml,<svg/>",
      "http://example.com/a.png",
      "/v1/comma/cas/ui/../escape.png",
    ]) {
      const badPayload: CirPayload = {
        ...okPayload,
        nodes: [
          {
            type: "Item",
            props: { title: "Bad", people: [{ name: "X", src: badSrc }] },
          },
        ],
      };
      expect(validateCirPayload(badPayload).ok, badSrc).toBe(false);
    }

    // v5ToCir must pass people[].src literally without compiling {secret} as an expression
    const v5Cir = v5ToCir({
      version: 5,
      summary: "People src literal",
      state: { secret: "LEAKED" },
      view: {
        type: "surface",
        title: "Team",
        people: [{ name: "Lin", src: "https://example.com/{secret}.png" }],
        children: [
          {
            type: "list",
            items: [
              {
                title: "Row",
                people: [{ name: "Mei", src: "https://example.com/{secret}.png" }],
              },
            ],
          },
        ],
      },
    });
    expect(validateCirPayload(v5Cir).ok).toBe(true);
    const surfacePeople = v5Cir.nodes[v5Cir.root]?.props?.people as Array<{
      name: unknown;
      src?: unknown;
    }>;
    expect(surfacePeople[0]?.src).toBe("https://example.com/{secret}.png");
    const listNode = v5Cir.nodes.find((n) => n.type === "List");
    const itemNode = v5Cir.nodes.find((n) => n.type === "Item");
    const listItems = listNode?.props?.items as
      | Array<{ people?: Array<{ name: unknown; src?: unknown }> }>
      | undefined;
    const itemPeople =
      (itemNode?.props?.people as
        | Array<{ name: unknown; src?: unknown }>
        | undefined) ??
      listItems?.[0]?.people ??
      [];
    expect(itemPeople[0]?.src).toBe("https://example.com/{secret}.png");
  });

  it("compiles v5 refresh actions to CIR ['refresh'] and runs them cleanly", () => {
    const cir = v5ToCir({
      version: 5,
      summary: "GitHub starter",
      view: {
        type: "surface",
        title: "GitHub",
        children: [
          {
            type: "button",
            label: "Update now",
            action: { refresh: true },
          },
        ],
      },
    });
    expect(validateCirPayload(cir).ok).toBe(true);
    const btn = cir.nodes.find((n) => n.type === "Button");
    expect(btn?.onPress).toBeTypeOf("number");
    const outcome = runCirHandler(cir, btn!.onPress!, {
      size: "large",
      now: 1_798_500_000_000,
      state: {},
    });
    expect(outcome.refresh).toBe(true);
    expect(outcome.request).toBeUndefined();
    expect(outcome.stateChanged).toBe(false);
  });
});
