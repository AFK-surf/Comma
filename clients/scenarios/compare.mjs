#!/usr/bin/env node
// Wave 3-1 Fail-Closed L0/L1/L2 Scenario Verification & Baseline Diff CLI (total harness infra <= 900L).
import fs from "node:fs";
import path from "node:path";
import { parseArgs } from "node:util";
const L0 = (
  "sendRequests replyCount draftVisible sidebarOpen headlineRestored " +
  "hoverCardVisible menuOpen sidebarConversationOpen browserInputs browserControlling focusActive"
).split(" ");
const readJson = (p) => JSON.parse(fs.readFileSync(p, "utf8"));
const toMap = (r) => new Map((r?.checkpoints ?? []).map((c) => [c.id, c]));
const over = (a, b, t) => Math.abs((a ?? 0) - (b ?? 0)) > t;
const okRect = (r) =>
  typeof r?.visible === "boolean" &&
  ["x", "y", "w", "h"].every((f) => Number.isFinite(r[f])) &&
  (!r.visible || (r.w > 0 && r.h > 0));
const inViewport = (r, [w, h]) =>
  r?.visible === true &&
  okRect(r) &&
  r.x >= 0 &&
  r.y >= 0 &&
  r.x + r.w <= w &&
  r.y + r.h <= h;
const okFault = (v) => Number.isInteger(v) && v === 0;
const okRing = (fa) =>
  Number.isFinite(fa?.ringWidth) &&
  fa.ringWidth >= 1.0 &&
  Number.isFinite(fa?.ringAlpha) &&
  fa.ringAlpha > 0.05;
const anchorDx = (l1) =>
  Math.abs((l1?.["hover.card"]?.x ?? 0) - (l1?.["task.chip"]?.x ?? 0));
// A documented header difference translates the entire checkpoint vertically.
// Always check raw viewport bounds and the native baseline before calibration.
const badBox = (a, b, dy) =>
  over(a.y - b.y, dy, 2) || ["x", "w", "h"].some((axis) => over(a[axis], b[axis], 2));

function loadSpecs(paths, fail, out = new Map()) {
  for (const p of paths) {
    if (fs.statSync(p).isDirectory())
      for (const e of fs.readdirSync(p)) loadSpecs([path.join(p, e)], fail, out);
    else if (p.endsWith(".json")) {
      const s = readJson(p);
      if (Array.isArray(s.scenarios)) continue;
      if (s.v === 1 && typeof s.id === "string" && s.id) out.set(s.id, s);
      else fail(p, "cli", "L0", "-", `unsupported spec version=${s.v}`);
    }
  }
  return out;
}
function checkEngine(spec, run, eng, fail) {
  const map = toMap(run);
  if (run.engine !== eng || map.size !== run.checkpoints?.length)
    fail(spec.id, eng, "L0", "-", "invalid run engine or duplicate checkpoint");
  let [restX, prevT, stepped, checks] = [null, -1, false, 0];
  for (const st of spec.steps ?? []) {
    if (st.op !== "check") {
      stepped = stepped || ["act", "step_frames", "settle"].includes(st.op);
      continue;
    }
    checks += 1;
    const delta = st.knownDelta;
    if (
      delta !== undefined &&
      (!Number.isFinite(delta?.dy) ||
        Math.abs(delta.dy) > 48 ||
        typeof delta.reason !== "string" ||
        !delta.reason.trim() ||
        Object.keys(delta).some((key) => !["dy", "reason"].includes(key)))
    )
      fail(spec.id, eng, "L1", st.id, "invalid knownDelta");
    const cp = map.get(st.id);
    if (!cp) {
      fail(spec.id, eng, "L0", st.id, "missing checkpoint");
      continue;
    }
    const badT =
      !Number.isInteger(cp.t_ms) ||
      cp.t_ms < 0 ||
      cp.t_ms % 16 !== 0 ||
      (stepped && cp.t_ms <= 0) ||
      (prevT >= 0 && cp.t_ms <= prevT);
    if (badT) fail(spec.id, eng, "CLOCK", st.id, `t_ms=${cp.t_ms}`);
    prevT = cp.t_ms;
    const [exp, l0, l1, l2] = [st.expect ?? {}, cp.l0 ?? {}, cp.l1 ?? {}, cp.l2 ?? {}];
    if (typeof l0.route !== "string" || !l0.route)
      fail(spec.id, eng, "L0", st.id, "missing route");
    for (const node of st.nodes ?? []) {
      if (
        node === "focused.active"
          ? typeof l1[node]?.focusRingVisible !== "boolean"
          : !okRect(l1[node])
      )
        fail(spec.id, eng, "L1", st.id, `missing or invalid ${node}`);
      else if (
        node !== "focused.active" &&
        l1[node].visible &&
        (!spec.env?.viewport || !inViewport(l1[node], spec.env.viewport))
      )
        fail(spec.id, eng, "L1", st.id, `${node} outside viewport`);
    }
    for (const k of [...L0, "route"])
      if (k in exp && l0[k] !== exp[k])
        fail(spec.id, eng, "L0", st.id, `${k}: got ${l0[k]}, expected ${exp[k]}`);
    if (
      "browserInputsMin" in exp &&
      (!Number.isInteger(l0.browserInputs) || l0.browserInputs < exp.browserInputsMin)
    )
      fail(spec.id, eng, "L0", st.id, `browserInputs<${exp.browserInputsMin}`);
    if ("anchorMaxDeltaPx" in exp) {
      const [c, h] = [l1["task.chip"], l1["hover.card"]];
      if (
        !spec.env?.viewport ||
        ![c, h].every((rect) => inViewport(rect, spec.env.viewport))
      )
        fail(spec.id, eng, "L1", st.id, "anchor outside viewport");
      const dx = c?.visible && h?.visible ? Math.abs(h.x - c.x) : Infinity;
      if (dx > exp.anchorMaxDeltaPx)
        fail(spec.id, eng, "L1", st.id, `anchor delta ${dx.toFixed(2)}px`);
    }
    const fa = l1["focused.active"];
    if (
      "focusRingVisible" in exp &&
      (fa?.focusRingVisible !== exp.focusRingVisible ||
        (exp.focusRingVisible && !okRing(fa)))
    )
      fail(spec.id, eng, "L1", st.id, "focus ring check failed");
    if (st.id === "rest" && l1["home.headline"]) restX = l1["home.headline"].x;
    if (
      exp.headlineRestored &&
      restX !== null &&
      l1["home.headline"] &&
      over(l1["home.headline"].x, restX, eng === "pion" ? 0.01 : 1.0)
    )
      fail(spec.id, eng, "L2", st.id, "headline jump");
    if (eng === "pion" && (!okFault(l2.scrollFaults) || !okFault(l2.fanoutFaults)))
      fail(spec.id, eng, "L2", st.id, "scroll/fanout fault");
    if (eng === "js" && l2.framesRecorded !== cp.t_ms / 16)
      fail(spec.id, eng, "CLOCK", st.id, "frame count does not match time");
    if (spec.reducedMotionCheck && st.id === "settled") {
      const reduced =
        eng === "pion"
          ? l2.reducedMotion1FrameOk === true
          : l2.reducedMotionFrames === 1;
      if (!reduced) fail(spec.id, eng, "L2", st.id, "reducedMotion 1-frame failed");
    }
  }
  if (map.size !== checks) fail(spec.id, eng, "L0", "-", "checkpoint count differs");
  if (!checks) fail(spec.id, eng, "L0", "-", "no check steps");
}
function diffRuns(spec, pRun, jRun, bRun, hasBase, fail) {
  const [pMap, jMap, bMap] = [toMap(pRun), toMap(jRun), toMap(bRun)];
  const specCps = (spec.steps ?? []).filter((s) => s.op === "check");
  const specIds = new Set(specCps.map((s) => s.id));
  if (hasBase && !bRun) fail(spec.id, "pion-reg", "L1", "-", "missing baseline");
  if (hasBase && bRun)
    for (const bc of bRun.checkpoints ?? [])
      if (!specIds.has(bc.id) || !pMap.has(bc.id))
        fail(spec.id, "pion-reg", "L0", bc.id, "missing baseline cp");
  for (const st of specCps) {
    const [p, j, b, exp] = [
      pMap.get(st.id),
      jMap.get(st.id),
      bMap.get(st.id),
      st.expect ?? {},
    ];
    if (p && j) {
      if (p.t_ms !== j.t_ms) fail(spec.id, "diff", "CLOCK", st.id, "t_ms diff");
      if (p.l0?.route !== j.l0?.route) fail(spec.id, "diff", "L0", st.id, "route diff");
      for (const k of L0)
        if (
          (k in exp || (k === "browserInputs" && "browserInputsMin" in exp)) &&
          k in (p.l0 ?? {}) &&
          k in (j.l0 ?? {}) &&
          p.l0[k] !== j.l0[k]
        )
          fail(spec.id, "diff", "L0", st.id, `${k} diff`);
      if (
        "anchorMaxDeltaPx" in exp &&
        over(anchorDx(p.l1), anchorDx(j.l1), exp.anchorMaxDeltaPx)
      )
        fail(spec.id, "diff", "L1", st.id, "anchor delta diff");
      for (const nk of st.nodes ?? []) {
        const [pv, jv] = [p.l1?.[nk], j.l1?.[nk]];
        if (Boolean(pv?.visible) !== Boolean(jv?.visible))
          fail(spec.id, "diff", "L1", st.id, `${nk} vis`);
        else if (
          pv?.visible &&
          okRect(pv) &&
          okRect(jv) &&
          badBox(pv, jv, st.knownDelta?.dy ?? 0)
        )
          fail(spec.id, "diff", "L1", st.id, `${nk} geom diff`);
      }
    }
    if (hasBase && p) {
      if (!b) fail(spec.id, "pion-reg", "L1", st.id, "missing baseline cp");
      else {
        if (p.t_ms !== b.t_ms) fail(spec.id, "pion-reg", "CLOCK", st.id, "t_ms drift");
        if (p.l0?.route !== b.l0?.route)
          fail(spec.id, "pion-reg", "L0", st.id, "route drift");
        for (const nk of st.nodes ?? []) {
          const [nv, bv] = [p.l1?.[nk], b.l1?.[nk]];
          if (!nv || !bv) fail(spec.id, "pion-reg", "L1", st.id, `missing ${nk}`);
          else if (nk === "focused.active") {
            const ok =
              nv.focusRingVisible === bv.focusRingVisible &&
              Number.isFinite(nv.ringWidth) &&
              Number.isFinite(nv.ringAlpha) &&
              !over(nv.ringWidth, bv.ringWidth, 0.01) &&
              !over(nv.ringAlpha, bv.ringAlpha, 0.01);
            if (!ok) fail(spec.id, "pion-reg", "L1", st.id, "focus ring drift");
          } else if (Boolean(nv.visible) !== Boolean(bv.visible))
            fail(spec.id, "pion-reg", "L1", st.id, `${nk} vis`);
          else if (nv.visible && (!okRect(nv) || !okRect(bv)))
            fail(spec.id, "pion-reg", "L1", st.id, `${nk} bad geom`);
          else if (nv.visible)
            for (const f of ["x", "y", "w", "h"])
              if (over(nv[f], bv[f], 0.01))
                fail(spec.id, "pion-reg", "L1", st.id, `${nk}.${f}`);
        }
      }
    }
  }
}
const { values } = parseArgs({
  options: {
    pion: { type: "string" },
    js: { type: "string" },
    baseline: { type: "string" },
    scenarios: { type: "string", default: import.meta.dirname },
  },
});
const failures = [];
const fail = (scenario, engine, layer, cp, msg) =>
  failures.push({ scenario, engine, layer, cp, msg });
const specs = loadSpecs(values.scenarios.split(",").filter(Boolean), fail);
function readRuns(file, engine) {
  const report = readJson(file);
  if (report.engine !== engine || !Array.isArray(report.scenarios)) {
    fail("-", engine, "L0", "-", "invalid report");
    return new Map();
  }
  const runs = new Map(report.scenarios.map((run) => [run.id, run]));
  if (runs.size !== report.scenarios.length)
    fail("-", engine, "L0", "-", "duplicate scenario");
  for (const id of runs.keys())
    if (!specs.has(id)) fail(id, engine, "L0", "-", "unexpected scenario");
  return runs;
}
const pionRuns = readRuns(values.pion, "pion");
const jsRuns = values.js === undefined ? null : readRuns(values.js, "js");
const baseRuns =
  values.baseline === undefined ? null : readRuns(values.baseline, "pion");
let checked = 0;
if (!specs.size) fail("-", "cli", "L0", "-", "no scenarios");
for (const [id, spec] of specs) {
  const pr = pionRuns.get(id);
  if (!pr) {
    fail(id, "pion", "L0", "-", "missing pion run");
    continue;
  }
  checked += 1;
  checkEngine(spec, pr, "pion", fail);
  const jr = jsRuns?.get(id);
  if (jsRuns && !jr) fail(id, "js", "L0", "-", "missing js run");
  if (jr) checkEngine(spec, jr, "js", fail);
  diffRuns(spec, pr, jr, baseRuns?.get(id), Boolean(baseRuns), fail);
}
console.log(
  JSON.stringify({ ok: !failures.length, checked, failed: failures.length, failures })
);
process.exit(failures.length ? 1 : 0);
