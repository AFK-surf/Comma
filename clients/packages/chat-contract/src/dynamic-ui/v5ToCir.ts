/**
 * Pure lossless adapter converting legacy v4/v5 `DeclarativeUiPayload` JSON
 * into `CIR v1` (`CirPayload`), enabling a single unified rendering pipeline
 * with zero dual-stack code.
 */

import {
  CIR_FORMAT,
  CIR_VERSION,
  isForbiddenKey,
  isValidCirStateKey,
  type CirExpr,
  type CirExprRef,
  type CirHandler,
  type CirHandlerOp,
  type CirNode,
  type CirPayload,
  type CirStateSlot,
  type CirSvgShape,
  type CirValue,
} from "./cir";
import {
  isDeclarativeViewPayload,
  isSafeSvgShape,
  isValidStateKey,
  sanitizeState,
  type DeclarativeUiPayload,
  type ViewAction,
  type ViewNode,
  type ViewPerson,
  type ViewSvgShape,
  type ViewTableCell,
} from "./viewTree";

/**
 * Legacy v4/v5 allowed `constructor` and `prototype` as own-property state keys,
 * whereas CIR v1 strictly forbids them. Isolate legacy keys under a safe prefix
 * during v5 -> CIR normalization so raw CIR remains strictly hardened.
 */
function v5SafeKey(key: string): string | null {
  if (!isValidStateKey(key)) return null;
  if (isForbiddenKey(key)) return `v5_safe_${key}`;
  return isValidCirStateKey(key) ? key : null;
}

type Builder = {
  consts: CirValue[];
  exprs: CirExpr[];
  handlers: CirHandler[];
  nodes: CirNode[];
  stateKeys: string[];
  addConst: (v: CirValue) => number;
  addExpr: (e: CirExpr) => number;
  addHandler: (h: CirHandler) => number;
  addNode: (n: CirNode) => number;
};

function createBuilder(stateKeys: string[]): Builder {
  const consts: CirValue[] = [];
  const exprs: CirExpr[] = [];
  const handlers: CirHandler[] = [];
  const nodes: CirNode[] = [];
  return {
    consts,
    exprs,
    handlers,
    nodes,
    stateKeys,
    addConst(v) {
      consts.push(v);
      return consts.length - 1;
    },
    addExpr(e) {
      exprs.push(e);
      return exprs.length - 1;
    },
    addHandler(h) {
      handlers.push(h);
      return handlers.length - 1;
    },
    addNode(n) {
      nodes.push(n);
      return nodes.length - 1;
    },
  };
}

/** Compiles a v5 `when` string (`key`, `!key`, `key=val`, `key!=val`, `$size=a|b`) to a CIR exprId. */
function compileWhen(b: Builder, when: string | undefined): number | undefined {
  if (when === undefined) return undefined;
  const trimmed = when.trim();
  if (trimmed.length === 0 || trimmed.length > 80) return undefined;

  const sizeMatch = /^\$size\s*(!=|=)([\s\S]*)$/.exec(trimmed);
  if (sizeMatch) {
    const names = sizeMatch[2]!
      .split("|")
      .map((s) => {
        const t = s.trim();
        return t === "regular" ? "small" : t;
      })
      .filter((s) => s.length > 0);
    const checks: CirExpr[] = names.map((name) => ["eq", ["env", "size"], name]);
    const matched: CirExpr =
      checks.length === 0
        ? false
        : checks.length === 1
          ? checks[0]!
          : ["or", ...checks];
    return b.addExpr(sizeMatch[1] === "!=" ? ["not", matched] : matched);
  }

  const neqIdx = trimmed.indexOf("!=");
  if (neqIdx > 0) {
    const key = v5SafeKey(trimmed.slice(0, neqIdx).trim());
    const expected = trimmed.slice(neqIdx + 2).trim();
    if (!key) return b.addExpr(false);
    return b.addExpr(["neq", ["concat", ["state", key]], expected]);
  }
  const eqIdx = trimmed.indexOf("=");
  if (eqIdx > 0) {
    const key = v5SafeKey(trimmed.slice(0, eqIdx).trim());
    const expected = trimmed.slice(eqIdx + 1).trim();
    if (!key) return b.addExpr(false);
    return b.addExpr(["eq", ["concat", ["state", key]], expected]);
  }
  if (trimmed.startsWith("!")) {
    const key = v5SafeKey(trimmed.slice(1).trim());
    if (!key) return b.addExpr(false);
    return b.addExpr([
      "or",
      ["not", ["state", key]],
      ["eq", ["trim", ["concat", ["state", key]]], ""],
    ]);
  }
  const key = v5SafeKey(trimmed);
  if (!key) return b.addExpr(false);
  return b.addExpr([
    "and",
    ["state", key],
    ["neq", ["trim", ["concat", ["state", key]]], ""],
  ]);
}

/** Compiles a v5 bounded arithmetic expression string into a CIR expression AST. */
function parseArithToCir(source: string): CirExpr | null {
  const s = source.trim();
  if (!s || s.length > 128) return null;
  const tokens: Array<{ k: "n" | "i" | "o"; v: string | number }> = [];
  let i = 0;
  while (i < s.length) {
    const ch = s[i]!;
    if (ch === " " || ch === "\t" || ch === "\n" || ch === "\r") {
      i++;
      continue;
    }
    if ("+-*/(),".includes(ch)) {
      tokens.push({ k: "o", v: ch });
      i++;
      continue;
    }
    if ((ch >= "0" && ch <= "9") || ch === ".") {
      let j = i;
      let dots = 0;
      while (
        j < s.length &&
        ((s[j]! >= "0" && s[j]! <= "9") || (s[j] === "." && dots++ === 0))
      ) {
        j++;
      }
      const raw = s.slice(i, j);
      const num = Number(raw);
      if (raw === "." || !Number.isFinite(num)) return null;
      tokens.push({ k: "n", v: num });
      i = j;
      continue;
    }
    if ((ch >= "a" && ch <= "z") || (ch >= "A" && ch <= "Z") || ch === "_") {
      let j = i;
      while (j < s.length && /[a-zA-Z0-9_.]/.test(s[j]!)) j++;
      tokens.push({ k: "i", v: s.slice(i, j) });
      i = j;
      continue;
    }
    return null;
  }
  if (tokens.length === 0) return null;

  let pos = 0;
  const parseAdd = (d: number): CirExpr => {
    if (d > 12) throw Error("d");
    let left = parseMul(d + 1);
    while (
      tokens[pos]?.k === "o" &&
      (tokens[pos]!.v === "+" || tokens[pos]!.v === "-")
    ) {
      const op = tokens[pos++]!.v;
      const right = parseMul(d + 1);
      left = [op === "+" ? "add" : "sub", left, right];
    }
    return left;
  };
  const parseMul = (d: number): CirExpr => {
    if (d > 12) throw Error("d");
    let left = parseUnary(d + 1);
    while (
      tokens[pos]?.k === "o" &&
      (tokens[pos]!.v === "*" || tokens[pos]!.v === "/")
    ) {
      const op = tokens[pos++]!.v;
      const right = parseUnary(d + 1);
      left = [op === "*" ? "mul" : "div", left, right];
    }
    return left;
  };
  const parseUnary = (d: number): CirExpr => {
    if (d > 12) throw Error("d");
    if (tokens[pos]?.k === "o" && tokens[pos]!.v === "-") {
      pos++;
      return ["neg", parseUnary(d + 1)];
    }
    if (tokens[pos]?.k === "o" && tokens[pos]!.v === "+") {
      pos++;
      return parseUnary(d + 1);
    }
    const t = tokens[pos++];
    if (!t) throw Error("eof");
    if (t.k === "n") return t.v as number;
    if (t.k === "o" && t.v === "(") {
      const v = parseAdd(d + 1);
      if (tokens[pos++]?.v !== ")") throw Error(")");
      return v;
    }
    if (t.k === "i") {
      const name = t.v as string;
      if (tokens[pos]?.k === "o" && tokens[pos]!.v === "(") {
        pos++;
        const args: CirExpr[] = [];
        if (tokens[pos]?.v !== ")") {
          while (true) {
            if (args.length >= 2) throw Error("args");
            args.push(parseAdd(d + 1));
            if (tokens[pos]?.v === ",") {
              pos++;
              continue;
            }
            break;
          }
        }
        if (tokens[pos++]?.v !== ")") throw Error(")");
        if (
          name === "round" ||
          name === "floor" ||
          name === "ceil" ||
          name === "abs" ||
          name === "min" ||
          name === "max"
        ) {
          return [name, ...args];
        }
        throw Error("fn");
      }
      const safeName = v5SafeKey(name);
      if (!safeName) throw Error("key");
      return ["state", safeName];
    }
    throw Error("tok");
  };

  try {
    const ast = parseAdd(0);
    return pos === tokens.length ? ast : null;
  } catch {
    return null;
  }
}

/** Compiles a v5 `{expr}` template string to a CIR exprId (or plain string if static). */
function compileTemplate(
  b: Builder,
  tpl: string,
  allowStateDump = false
): string | { $expr: number } {
  if (!tpl.includes("{") && !tpl.includes("}")) return tpl;
  const parts: CirExpr[] = [];
  let buf = "";
  let i = 0;
  const flush = () => {
    if (buf.length > 0) {
      parts.push(buf);
      buf = "";
    }
  };
  while (i < tpl.length) {
    const ch = tpl[i]!;
    if (ch === "{" && tpl[i + 1] === "{") {
      buf += "{";
      i += 2;
      continue;
    }
    if (ch === "}" && tpl[i + 1] === "}") {
      buf += "}";
      i += 2;
      continue;
    }
    if (ch === "{") {
      const end = tpl.indexOf("}", i + 1);
      if (end > i + 1) {
        const inner = tpl.slice(i + 1, end).trim();
        if (allowStateDump && inner === "$state") {
          flush();
          const lines: CirExpr[] = [];
          for (let k = 0; k < b.stateKeys.length; k++) {
            const sk = b.stateKeys[k]!;
            lines.push([
              "if",
              ["hasState", sk],
              ["concat", `${sk}: `, ["coalesce", ["state", sk], ""], "\n"],
              "",
            ]);
          }
          parts.push(lines.length > 0 ? ["trim", ["concat", ...lines]] : "");
          i = end + 1;
          continue;
        }
        const safeInner = v5SafeKey(inner);
        if (safeInner) {
          flush();
          parts.push([
            "if",
            ["hasState", safeInner],
            ["coalesce", ["state", safeInner], ""],
            0,
          ]);
          i = end + 1;
          continue;
        }
        const arith = parseArithToCir(inner);
        if (arith !== null) {
          flush();
          parts.push(arith);
          i = end + 1;
          continue;
        }
      }
    }
    buf += ch;
    i++;
  }
  flush();
  if (parts.length === 0) return "";
  if (parts.length === 1 && typeof parts[0] === "string") return parts[0];
  return { $expr: b.addExpr(["concat", ...parts]) };
}

function compileNumeric(b: Builder, v: number | string): number | { $expr: number } {
  if (typeof v === "number") return Number.isFinite(v) ? v : 0;
  const t = v.trim();
  const unwrapped = t.startsWith("{") && t.endsWith("}") ? t.slice(1, -1).trim() : t;
  const ast = parseArithToCir(unwrapped);
  if (ast === null) return 0;
  return { $expr: b.addExpr(ast) };
}

function compileAction(b: Builder, action: ViewAction): number {
  const ops: CirHandlerOp[] = [];
  if ("set" in action && action.set && typeof action.set === "object") {
    for (const [k, v] of Object.entries(action.set)) {
      const sk = v5SafeKey(k);
      if (sk) {
        ops.push(["set", sk, b.addExpr(["const", b.addConst(v)])]);
      }
    }
  } else if ("toggle" in action) {
    const sk = v5SafeKey(action.toggle);
    if (sk) ops.push(["toggle", sk]);
  } else if ("inc" in action) {
    const sk = v5SafeKey(action.inc);
    if (sk) {
      const byExpr = b.addExpr(["const", b.addConst(action.by ?? 1)]);
      const minExpr: CirExprRef | undefined =
        typeof action.min === "number"
          ? b.addExpr(["const", b.addConst(action.min)])
          : undefined;
      const maxExpr: CirExprRef | undefined =
        typeof action.max === "number"
          ? b.addExpr(["const", b.addConst(action.max)])
          : undefined;
      if (maxExpr !== undefined) {
        ops.push(["inc", sk, byExpr, minExpr ?? null, maxExpr]);
      } else if (minExpr !== undefined) {
        ops.push(["inc", sk, byExpr, minExpr]);
      } else {
        ops.push(["inc", sk, byExpr]);
      }
    }
  } else if ("request" in action && typeof action.request === "string") {
    const compiled = compileTemplate(b, action.request, true);
    const exprId =
      typeof compiled === "string"
        ? b.addExpr(["const", b.addConst(compiled)])
        : compiled.$expr;
    ops.push(["request", exprId]);
  } else if ("openUrl" in action && typeof action.openUrl === "string") {
    ops.push(["openUrl", b.addExpr(["const", b.addConst(action.openUrl)])]);
  } else if ("expand" in action && action.expand === true) {
    ops.push(["expand"]);
  } else if ("refresh" in action && action.refresh === true) {
    ops.push(["refresh"]);
  }
  return b.addHandler(ops);
}

function convertSvgShape(shape: ViewSvgShape): CirSvgShape {
  const tone = shape.tone ?? "neutral";
  const base = {
    fill: shape.fill ? tone : "none",
    stroke: shape.fill ? "none" : tone,
    ...(shape.strokeWidth !== undefined ? { strokeWidth: shape.strokeWidth } : {}),
    ...(shape.dash ? { strokeDasharray: "4 3" } : {}),
    ...(shape.opacity !== undefined ? { opacity: shape.opacity } : {}),
    tone,
  };
  switch (shape.type) {
    case "path":
      return { ...base, type: "Path", d: shape.d };
    case "circle":
      return { ...base, type: "Circle", cx: shape.cx, cy: shape.cy, r: shape.r };
    case "line":
      return {
        ...base,
        type: "Line",
        x1: shape.x1,
        y1: shape.y1,
        x2: shape.x2,
        y2: shape.y2,
      };
    case "rect":
      return {
        ...base,
        type: "Rect",
        x: shape.x,
        y: shape.y,
        width: shape.width,
        height: shape.height,
        ...(shape.rx !== undefined ? { rx: shape.rx } : {}),
      };
    case "polyline":
      return { ...base, type: "Polyline", points: shape.points };
    case "polygon":
      return { ...base, type: "Polygon", points: shape.points };
    case "text":
      return {
        ...base,
        type: "Text",
        x: shape.x,
        y: shape.y,
        text: shape.text,
        ...(shape.anchor ? { anchor: shape.anchor } : {}),
        ...(shape.size !== undefined ? { size: shape.size } : {}),
      };
  }
}

function compileNode(b: Builder, node: ViewNode): number {
  const when = compileWhen(b, node.when);
  const base = when !== undefined ? { when } : {};
  const mapChildren = (list: readonly ViewNode[]) => list.map((c) => compileNode(b, c));
  const words = (template: string) => compileTemplate(b, template);
  const person = (p: ViewPerson) =>
    typeof p === "string"
      ? words(p)
      : { name: words(p.name), ...(p.src !== undefined ? { src: p.src } : {}) };
  const cell = (value: ViewTableCell) => {
    if (typeof value === "string") return words(value);
    if (value === null || typeof value !== "object") return value;
    return {
      ...value,
      text: words(value.text),
      ...(value.badge !== undefined ? { badge: words(value.badge) } : {}),
    };
  };

  switch (node.type) {
    case "surface":
      return b.addNode({
        ...base,
        type: "Surface",
        props: {
          ...(node.title !== undefined
            ? { title: compileTemplate(b, node.title) }
            : {}),
          ...(node.subtitle !== undefined
            ? { subtitle: compileTemplate(b, node.subtitle) }
            : {}),
          ...(node.meta !== undefined ? { meta: compileTemplate(b, node.meta) } : {}),
          ...(node.badge !== undefined
            ? { badge: compileTemplate(b, node.badge) }
            : {}),
          ...(node.status ? { status: node.status } : {}),
          ...(node.people ? { people: node.people.map(person) } : {}),
          ...(node.tone ? { tone: node.tone } : {}),
          ...(node.source ? { source: words(node.source) } : {}),
          ...(node.observedAt ? { observedAt: node.observedAt } : {}),
          ...(node.icon ? { icon: node.icon } : {}),
          ...(node.density ? { density: node.density } : {}),
        },
        children: mapChildren(node.children),
      });
    case "inset":
      return b.addNode({
        ...base,
        type: "Inset",
        props: node.gap ? { gap: node.gap } : {},
        children: mapChildren(node.children),
      });
    case "stack":
      return b.addNode({
        ...base,
        type: "Stack",
        props: {
          ...(node.gap ? { gap: node.gap } : {}),
          ...(node.align ? { align: node.align } : {}),
        },
        children: mapChildren(node.children),
      });
    case "row":
      return b.addNode({
        ...base,
        type: "Row",
        props: {
          ...(node.gap ? { gap: node.gap } : {}),
          ...(node.align ? { align: node.align } : {}),
          ...(node.justify ? { justify: node.justify } : {}),
          ...(node.wrap !== undefined ? { wrap: node.wrap } : {}),
        },
        children: mapChildren(node.children),
      });
    case "grid":
      return b.addNode({
        ...base,
        type: "Grid",
        props: {
          ...(node.cols ? { cols: node.cols } : {}),
          ...(node.gap ? { gap: node.gap } : {}),
        },
        children: mapChildren(node.children),
      });
    case "divider":
      return b.addNode({ ...base, type: "Divider" });
    case "text":
      return b.addNode({
        ...base,
        type: "Text",
        props: {
          text: compileTemplate(b, node.text),
          ...(node.role ? { role: node.role } : {}),
          ...(node.tone ? { tone: node.tone } : {}),
          ...(node.muted ? { muted: true } : {}),
          ...(node.bold ? { bold: true } : {}),
          ...(node.lines !== undefined ? { lines: node.lines } : {}),
          ...(node.emphasis
            ? { emphasis: node.emphasis.map((e) => compileTemplate(b, e)) }
            : {}),
        },
      });
    case "metric":
      return b.addNode({
        ...base,
        type: "Metric",
        props: {
          ...(node.label !== undefined
            ? { label: compileTemplate(b, node.label) }
            : {}),
          value:
            typeof node.value === "string"
              ? compileTemplate(b, node.value)
              : node.value,
          ...(node.unit !== undefined ? { unit: compileTemplate(b, node.unit) } : {}),
          ...(node.delta
            ? {
                delta: {
                  ...node.delta,
                  value: compileTemplate(b, node.delta.value),
                },
              }
            : {}),
          ...(node.caption !== undefined
            ? { caption: compileTemplate(b, node.caption) }
            : {}),
        },
      });
    case "badge":
      return b.addNode({
        ...base,
        type: "Badge",
        props: {
          label: compileTemplate(b, node.label),
          ...(node.status ? { status: node.status } : {}),
          ...(node.tone ? { tone: node.tone } : {}),
        },
      });
    case "progress":
      return b.addNode({
        ...base,
        type: "Progress",
        props: {
          ...(node.label !== undefined
            ? { label: compileTemplate(b, node.label) }
            : {}),
          ...(node.value !== undefined ? { value: compileNumeric(b, node.value) } : {}),
          ...(node.max !== undefined ? { max: node.max } : {}),
          ...(node.valueText !== undefined
            ? { valueText: compileTemplate(b, node.valueText) }
            : {}),
          ...(node.tone ? { tone: node.tone } : {}),
          ...(node.steps !== undefined ? { steps: node.steps } : {}),
          ...(node.segments
            ? {
                segments: node.segments.map((segment) => ({
                  ...segment,
                  label: words(segment.label),
                  ...(segment.valueText !== undefined
                    ? { valueText: words(segment.valueText) }
                    : {}),
                })),
              }
            : {}),
        },
      });
    case "gauge":
      return b.addNode({
        ...base,
        type: "Gauge",
        props: {
          value: compileNumeric(b, node.value),
          ...(node.min !== undefined ? { min: node.min } : {}),
          ...(node.max !== undefined ? { max: node.max } : {}),
          ...(node.valueText !== undefined
            ? { valueText: compileTemplate(b, node.valueText) }
            : {}),
          ...(node.label !== undefined
            ? { label: compileTemplate(b, node.label) }
            : {}),
          ...(node.ends ? { ends: node.ends.map(words) } : {}),
          ...(node.style ? { style: node.style } : {}),
          ...(node.tone ? { tone: node.tone } : {}),
        },
      });
    case "kv":
      return b.addNode({
        ...base,
        type: "Kv",
        props: {
          items: node.items.map((it) => ({
            ...it,
            label: compileTemplate(b, it.label),
            value:
              typeof it.value === "string" ? compileTemplate(b, it.value) : it.value,
            ...(it.badge !== undefined ? { badge: words(it.badge) } : {}),
          })),
        },
      });
    case "table":
      return b.addNode({
        ...base,
        type: "Table",
        props: {
          columns: node.columns.map(words),
          rows: node.rows.map((row) => row.map(cell)),
          ...(node.align ? { align: node.align } : {}),
        },
      });
    case "list":
      return b.addNode({
        ...base,
        type: "List",
        props: {
          ...(node.marker ? { marker: node.marker } : {}),
          items: node.items.map((item) => {
            const itemWhen = compileWhen(b, item.when);
            return {
              ...(itemWhen !== undefined ? { when: itemWhen } : {}),
              title: compileTemplate(b, item.title),
              ...(item.subtitle !== undefined
                ? { subtitle: compileTemplate(b, item.subtitle) }
                : {}),
              ...(item.lead !== undefined
                ? { lead: compileTemplate(b, item.lead) }
                : {}),
              ...(item.icon ? { icon: item.icon } : {}),
              ...(item.status ? { status: item.status } : {}),
              ...(item.people ? { people: item.people.map(person) } : {}),
              ...(item.tone ? { tone: item.tone } : {}),
              ...(item.meta !== undefined
                ? { meta: compileTemplate(b, item.meta) }
                : {}),
              ...(item.at ? { at: item.at } : {}),
              ...(item.badge !== undefined
                ? { badge: compileTemplate(b, item.badge) }
                : {}),
              ...(item.action ? { onPress: compileAction(b, item.action) } : {}),
            };
          }),
        },
      });
    case "chart":
      return b.addNode({
        ...base,
        type: "Chart",
        props: {
          chart: node.chart,
          ...(node.title !== undefined
            ? { title: compileTemplate(b, node.title) }
            : {}),
          ...(node.unit !== undefined ? { unit: compileTemplate(b, node.unit) } : {}),
          labels: node.labels,
          ...(node.values ? { values: node.values } : {}),
          ...(node.from ? { from: node.from } : {}),
          ...(node.max !== undefined ? { max: node.max } : {}),
          ...(node.highlight ? { highlight: node.highlight } : {}),
          ...(node.tone ? { tone: node.tone } : {}),
          ...(node.series ? { series: node.series } : {}),
        },
      });
    case "range_bar":
      return b.addNode({
        ...base,
        type: "RangeBar",
        props: {
          ...(node.label !== undefined
            ? { label: compileTemplate(b, node.label) }
            : {}),
          min: node.min,
          max: node.max,
          ...(node.ticks ? { ticks: node.ticks } : {}),
          ranges: node.ranges.map((range) => ({
            ...range,
            ...(range.label !== undefined ? { label: words(range.label) } : {}),
          })),
        },
      });
    case "tabs": {
      const bindKey = node.bind ? v5SafeKey(node.bind) : null;
      return b.addNode({
        ...base,
        type: "Tabs",
        props: {
          id: node.id,
          ...(bindKey ? { bind: bindKey } : {}),
          ...(node.active ? { active: node.active } : {}),
        },
        children: node.items.map((tab) =>
          b.addNode({
            type: "Tab",
            props: {
              id: tab.id,
              label: compileTemplate(b, tab.label),
              ...(tab.badge !== undefined
                ? { badge: compileTemplate(b, tab.badge) }
                : {}),
            },
            children: mapChildren(tab.body),
          })
        ),
      });
    }
    case "collapse": {
      const bindKey = node.bind ? v5SafeKey(node.bind) : null;
      return b.addNode({
        ...base,
        type: "Collapse",
        props: {
          title: compileTemplate(b, node.title),
          ...(node.subtitle !== undefined
            ? { subtitle: compileTemplate(b, node.subtitle) }
            : {}),
          ...(node.open !== undefined ? { open: node.open } : {}),
          ...(bindKey ? { bind: bindKey } : {}),
        },
        children: mapChildren(node.body),
      });
    }
    case "toggle": {
      const bindKey = v5SafeKey(node.bind) ?? node.bind;
      return b.addNode({
        ...base,
        type: "Toggle",
        props: {
          bind: bindKey,
          label: compileTemplate(b, node.label),
          ...(node.note !== undefined ? { note: compileTemplate(b, node.note) } : {}),
          ...(node.style ? { style: node.style } : {}),
        },
      });
    }
    case "slider": {
      const bindKey = v5SafeKey(node.bind) ?? node.bind;
      return b.addNode({
        ...base,
        type: "Slider",
        props: {
          bind: bindKey,
          label: compileTemplate(b, node.label),
          min: node.min,
          max: node.max,
          ...(node.step !== undefined ? { step: node.step } : {}),
          ...(node.unit !== undefined ? { unit: compileTemplate(b, node.unit) } : {}),
        },
      });
    }
    case "stepper": {
      const bindKey = v5SafeKey(node.bind) ?? node.bind;
      return b.addNode({
        ...base,
        type: "Stepper",
        props: {
          bind: bindKey,
          label: compileTemplate(b, node.label),
          min: node.min,
          max: node.max,
          ...(node.step !== undefined ? { step: node.step } : {}),
          ...(node.unit !== undefined ? { unit: compileTemplate(b, node.unit) } : {}),
        },
      });
    }
    case "segmented": {
      const bindKey = v5SafeKey(node.bind) ?? node.bind;
      return b.addNode({
        ...base,
        type: "Segmented",
        props: {
          bind: bindKey,
          ...(node.label !== undefined
            ? { label: compileTemplate(b, node.label) }
            : {}),
          options: node.options.map((o) => ({
            value: o.value,
            label: compileTemplate(b, o.label),
          })),
        },
      });
    }
    case "diff":
      return b.addNode({
        ...base,
        type: "Diff",
        props: {
          mode: "text",
          ...(node.title !== undefined
            ? { title: compileTemplate(b, node.title) }
            : {}),
          segments: node.segments,
        },
      });
    case "svg":
      return b.addNode({
        ...base,
        type: "Svg",
        props: {
          viewBox: node.viewBox,
          ...(node.ariaLabel ? { ariaLabel: node.ariaLabel } : {}),
          shapes: node.shapes.slice(0, 64).filter(isSafeSvgShape).map(convertSvgShape),
        },
      });
    case "button":
      return b.addNode({
        ...base,
        type: "Button",
        props: {
          label: compileTemplate(b, node.label),
          ...(node.variant ? { variant: node.variant } : {}),
        },
        onPress: compileAction(b, node.action),
      });
    case "link":
      return b.addNode({
        ...base,
        type: "LinkCard",
        props: {
          title: compileTemplate(b, node.label),
          href: node.href,
          compact: true,
          ...(node.detail !== undefined
            ? { detail: compileTemplate(b, node.detail) }
            : {}),
        },
      });
  }
}

function collectActionKeys(action: ViewAction | undefined, out: Set<string>): void {
  if (!action || typeof action !== "object") return;
  if ("set" in action && action.set && typeof action.set === "object") {
    for (const k of Object.keys(action.set)) {
      const sk = v5SafeKey(k);
      if (sk) out.add(sk);
    }
  } else if ("toggle" in action && typeof action.toggle === "string") {
    const sk = v5SafeKey(action.toggle);
    if (sk) out.add(sk);
  } else if ("inc" in action && typeof action.inc === "string") {
    const sk = v5SafeKey(action.inc);
    if (sk) out.add(sk);
  }
}

function collectV5StateKeys(node: ViewNode, out: Set<string>): void {
  if ("bind" in node && typeof node.bind === "string") {
    const sk = v5SafeKey(node.bind);
    if (sk) out.add(sk);
  }
  if ("action" in node && node.action) {
    collectActionKeys(node.action, out);
  }
  if ("children" in node && Array.isArray(node.children)) {
    for (const c of node.children) collectV5StateKeys(c, out);
  }
  if ("body" in node && Array.isArray(node.body)) {
    for (const c of node.body) collectV5StateKeys(c, out);
  }
  if (node.type === "tabs" && Array.isArray(node.items)) {
    for (const tab of node.items) {
      for (const c of tab.body) collectV5StateKeys(c, out);
    }
  }
  if (node.type === "list" && Array.isArray(node.items)) {
    for (const it of node.items) {
      if (it.action) collectActionKeys(it.action, out);
    }
  }
}

/**
 * Losslessly normalizes a legacy v4/v5 `DeclarativeUiPayload` into `CIR v1`.
 */
export function v5ToCir(payload: DeclarativeUiPayload): CirPayload {
  const cleanState = sanitizeState(payload.state);
  const state: Record<string, CirStateSlot> = {};
  const allKeys = new Set<string>();
  for (const key of Object.keys(cleanState)) {
    const sk = v5SafeKey(key);
    if (!sk) continue;
    allKeys.add(sk);
    const init = cleanState[key] ?? null;
    // v5 allows scalar type changes (e.g. checked: 0 -> true); keep slot as "any"
    // so save+restore preserves the updated scalar type.
    state[sk] = { type: "any", init, persist: true };
  }
  collectV5StateKeys(payload.view, allKeys);
  for (const sk of allKeys) {
    if (!(sk in state)) {
      // Declared without `init` so component defaults (e.g. Collapse.open=true)
      // are preserved while writes/restores/templates recognize the slot.
      state[sk] = { type: "any", persist: true };
    }
  }
  const builder = createBuilder(Array.from(allKeys));
  const root = compileNode(builder, payload.view);
  return {
    version: CIR_VERSION,
    format: CIR_FORMAT,
    summary: typeof payload.summary === "string" ? payload.summary : "",
    streaming: false,
    clock: "none",
    consts: builder.consts,
    data: {},
    state,
    exprs: builder.exprs,
    handlers: builder.handlers,
    nodes: builder.nodes,
    root,
    ...(payload.previous_ui_ref ? { previous_ui_ref: payload.previous_ui_ref } : {}),
  };
}

/**
 * Normalizes any native UI payload (CIR v1 or legacy v4/v5 view tree) into `CirPayload`,
 * or returns `null` if the payload is neither.
 */
export function normalizeToCir(payload: unknown): CirPayload | null {
  if (
    payload &&
    typeof payload === "object" &&
    !Array.isArray(payload) &&
    (payload as Record<string, unknown>).format === CIR_FORMAT &&
    (payload as Record<string, unknown>).version === CIR_VERSION
  ) {
    return payload as CirPayload;
  }
  if (isDeclarativeViewPayload(payload)) {
    return v5ToCir(payload);
  }
  return null;
}
