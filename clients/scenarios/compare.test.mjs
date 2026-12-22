import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import zlib from "node:zlib";

const dir = path.dirname(new URL(import.meta.url).pathname);
const compareBin = path.join(dir, "compare.mjs");
const visualBin = path.join(dir, "visual.mjs");

function runNode(script, args) {
  const r = spawnSync("node", [script, ...args], { encoding: "utf8" });
  return { status: r.status, out: r.stdout ? JSON.parse(r.stdout) : null };
}

function makeTempDir() {
  return fs.mkdtempSync(path.join(os.tmpdir(), "wave3-harness-test-"));
}

function mkRun(
  engine,
  t1,
  t2,
  inputs,
  x,
  { route = "home", w = 50, visible = true } = {}
) {
  return {
    engine,
    scenarios: [
      {
        id: "demo.case",
        engine,
        checkpoints: [
          {
            id: "c1",
            t_ms: t1,
            l0: { browserInputs: inputs, route },
            l1: { n1: { x, y: 10, w, h: 20, visible } },
            l2: { scrollFaults: 0, fanoutFaults: 0, framesRecorded: t1 / 16 },
          },
          {
            id: "c2",
            t_ms: t2,
            l0: { browserInputs: inputs, route },
            l1: { n1: { x, y: 10, w, h: 20, visible } },
            l2: { scrollFaults: 0, fanoutFaults: 0, framesRecorded: t2 / 16 },
          },
        ],
      },
    ],
  };
}

function crc32(b) {
  let c = 0xffffffff;
  for (const v of b) {
    c ^= v;
    for (let k = 0; k < 8; k += 1) c = (c >>> 1) ^ (c & 1 ? 0xedb88320 : 0);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function mkFr(ringWidth, ringAlpha, engine = "pion") {
  return {
    engine,
    scenarios: [
      {
        id: "focus.ring",
        engine,
        checkpoints: [
          {
            id: "focused",
            t_ms: 80,
            l0: { focusActive: true, route: "home" },
            l1: { "focused.active": { focusRingVisible: true, ringWidth, ringAlpha } },
            l2: { scrollFaults: 0, fanoutFaults: 0, framesRecorded: 5 },
          },
        ],
      },
    ],
  };
}

function pngChunk(t, d) {
  const [tb, l, cr] = [Buffer.from(t), Buffer.alloc(4), Buffer.alloc(4)];
  l.writeUInt32BE(d.length, 0);
  cr.writeUInt32BE(crc32(Buffer.concat([tb, d])), 0);
  return Buffer.concat([l, tb, d, cr]);
}

test("compare.mjs fails closed on 900px L1 diff, 1 vs 99 L0 diff, all t_ms=0, and empty baseline", () => {
  const tmp = makeTempDir();
  try {
    const spec = {
      v: 1,
      id: "demo.case",
      env: { viewport: [1440, 900] },
      steps: [
        { op: "check", id: "c1", nodes: ["n1"], expect: { browserInputsMin: 1 } },
        { op: "check", id: "c2", nodes: ["n1"], expect: { browserInputsMin: 1 } },
      ],
    };
    const sp = path.join(tmp, "s.json");
    fs.writeFileSync(sp, JSON.stringify(spec));

    const pPath = path.join(tmp, "p.json");
    const jPath = path.join(tmp, "j.json");
    const bPath = path.join(tmp, "b.json");

    // 1. 599px and 900px geometry diffs must exit 1
    fs.writeFileSync(pPath, JSON.stringify(mkRun("pion", 16, 32, 1, 100)));
    fs.writeFileSync(jPath, JSON.stringify(mkRun("js", 16, 32, 1, 699)));
    assert.equal(
      runNode(compareBin, ["--scenarios", sp, "--pion", pPath, "--js", jPath]).status,
      1,
      "599px L1 diff must fail"
    );
    fs.writeFileSync(jPath, JSON.stringify(mkRun("js", 16, 32, 1, 1000)));
    const rGeom = runNode(compareBin, [
      "--scenarios",
      sp,
      "--pion",
      pPath,
      "--js",
      jPath,
    ]);
    assert.equal(rGeom.status, 1, "900px L1 diff must fail");

    // 2. 1 vs 99 L0 input diff must exit 1 even though both >= browserInputsMin(1)
    fs.writeFileSync(jPath, JSON.stringify(mkRun("js", 16, 32, 99, 100)));
    const rInputs = runNode(compareBin, [
      "--scenarios",
      sp,
      "--pion",
      pPath,
      "--js",
      jPath,
    ]);
    assert.equal(rInputs.status, 1, "1 vs 99 L0 diff must fail");

    // 3. All t_ms=0 must exit 1
    fs.writeFileSync(pPath, JSON.stringify(mkRun("pion", 0, 0, 1, 100)));
    const rZero = runNode(compareBin, ["--scenarios", sp, "--pion", pPath]);
    assert.equal(rZero.status, 1, "all t_ms=0 must fail");

    // 4. Empty baseline must fail closed with exit 1
    fs.writeFileSync(pPath, JSON.stringify(mkRun("pion", 16, 32, 1, 100)));
    fs.writeFileSync(bPath, JSON.stringify({ engine: "pion", scenarios: [] }));
    const rBase = runNode(compareBin, [
      "--scenarios",
      sp,
      "--pion",
      pPath,
      "--baseline",
      bPath,
    ]);
    assert.equal(rBase.status, 1, "empty baseline must fail closed");

    // 5. JS delayed by 160ms must fail CLOCK diff
    fs.writeFileSync(jPath, JSON.stringify(mkRun("js", 176, 192, 1, 100)));
    assert.equal(
      runNode(compareBin, ["--scenarios", sp, "--pion", pPath, "--js", jPath]).status,
      1,
      "JS +160ms clock drift must fail"
    );

    // 6. Single-checkpoint scenario with t_ms=0 after act/step_frames must fail
    const s1Path = path.join(tmp, "s1.json");
    fs.writeFileSync(
      s1Path,
      JSON.stringify({
        v: 1,
        id: "focus.single",
        steps: [
          { op: "act", kind: "key", target: "document", value: "Tab" },
          { op: "step_frames", count: 2 },
          { op: "check", id: "focused", nodes: ["focused.active"], expect: {} },
        ],
      })
    );
    const p1Path = path.join(tmp, "p1.json");
    fs.writeFileSync(
      p1Path,
      JSON.stringify({
        engine: "pion",
        scenarios: [
          {
            id: "focus.single",
            engine: "pion",
            checkpoints: [{ id: "focused", t_ms: 0, l0: {}, l1: {}, l2: {} }],
          },
        ],
      })
    );
    assert.equal(
      runNode(compareBin, ["--scenarios", s1Path, "--pion", p1Path]).status,
      1,
      "single-checkpoint t_ms=0 after step must fail"
    );

    // 7. Route tampered to "other" must fail
    fs.writeFileSync(
      jPath,
      JSON.stringify(mkRun("js", 16, 32, 1, 100, { route: "other" }))
    );
    assert.equal(
      runNode(compareBin, ["--scenarios", sp, "--pion", pPath, "--js", jPath]).status,
      1,
      "tampered route must fail"
    );

    // 8. 900px width blowup must fail
    fs.writeFileSync(jPath, JSON.stringify(mkRun("js", 16, 32, 1, 100, { w: 950 })));
    assert.equal(
      runNode(compareBin, ["--scenarios", sp, "--pion", pPath, "--js", jPath]).status,
      1,
      "900px width blowup must fail"
    );

    // 9. Baseline visible flip must fail
    fs.writeFileSync(
      bPath,
      JSON.stringify(mkRun("pion", 16, 32, 1, 100, { visible: false }))
    );
    assert.equal(
      runNode(compareBin, ["--scenarios", sp, "--pion", pPath, "--baseline", bPath])
        .status,
      1,
      "baseline visible flip must fail"
    );

    // 9b. Deleting x from a visible node must fail closed in both baseline and cross-engine modes
    const noX = mkRun("pion", 16, 32, 1, 100);
    delete noX.scenarios[0].checkpoints[0].l1.n1.x;
    const noXPath = path.join(tmp, "nox.json");
    fs.writeFileSync(noXPath, JSON.stringify(noX));
    fs.writeFileSync(bPath, JSON.stringify(mkRun("pion", 16, 32, 1, 100)));
    assert.equal(
      runNode(compareBin, ["--scenarios", sp, "--pion", noXPath, "--baseline", bPath])
        .status,
      1,
      "missing x on visible node must fail baseline compare"
    );
    assert.equal(
      runNode(compareBin, ["--scenarios", sp, "--pion", pPath, "--js", noXPath]).status,
      1,
      "missing x on visible node must fail cross-engine compare"
    );

    // 9c. Deleting spec check step while baseline expects it must fail closed
    const noCheckSpec = path.join(tmp, "no-check.json");
    fs.writeFileSync(
      noCheckSpec,
      JSON.stringify({
        v: 1,
        id: "demo.case",
        steps: [{ op: "step_frames", count: 1 }],
      })
    );
    const emptyRun = path.join(tmp, "empty-cp.json");
    fs.writeFileSync(
      emptyRun,
      JSON.stringify({
        engine: "pion",
        scenarios: [{ id: "demo.case", engine: "pion", checkpoints: [] }],
      })
    );
    assert.equal(
      runNode(compareBin, [
        "--scenarios",
        noCheckSpec,
        "--pion",
        emptyRun,
        "--baseline",
        bPath,
      ]).status,
      1,
      "deleting spec check must fail closed"
    );

    // 9d. Unsupported spec version must fail closed
    const badVerSpec = path.join(tmp, "bad-ver.json");
    fs.writeFileSync(
      badVerSpec,
      JSON.stringify({ v: 99, id: "demo.case", steps: spec.steps })
    );
    assert.equal(
      runNode(compareBin, ["--scenarios", badVerSpec, "--pion", pPath]).status,
      1,
      "unsupported spec version must fail closed"
    );

    // 9e. Missing scrollFaults / fanoutFaults must fail closed
    const noFaults = mkRun("pion", 16, 32, 1, 100);
    delete noFaults.scenarios[0].checkpoints[0].l2.scrollFaults;
    delete noFaults.scenarios[0].checkpoints[0].l2.fanoutFaults;
    const noFaultsPath = path.join(tmp, "no-faults.json");
    fs.writeFileSync(noFaultsPath, JSON.stringify(noFaults));
    assert.equal(
      runNode(compareBin, ["--scenarios", sp, "--pion", noFaultsPath]).status,
      1,
      "missing scrollFaults/fanoutFaults must fail closed"
    );

    // 9f. Focus ring with zero width or transparent alpha must fail closed (keeping focusActive=true)
    const frSpec = path.join(tmp, "fr-spec.json");
    fs.writeFileSync(
      frSpec,
      JSON.stringify({
        v: 1,
        id: "focus.ring",
        steps: [
          { op: "act", kind: "key", target: "document", value: "Tab" },
          {
            op: "check",
            id: "focused",
            nodes: ["focused.active"],
            expect: { focusActive: true, focusRingVisible: true },
          },
        ],
      })
    );
    const frZeroW = path.join(tmp, "fr-zero-w.json");
    const frZeroA = path.join(tmp, "fr-zero-a.json");
    const frOk = path.join(tmp, "fr-ok.json");
    fs.writeFileSync(frZeroW, JSON.stringify(mkFr(0, 0.24)));
    fs.writeFileSync(frZeroA, JSON.stringify(mkFr(4, 0)));
    fs.writeFileSync(frOk, JSON.stringify(mkFr(4, 0.24)));
    assert.equal(
      runNode(compareBin, ["--scenarios", frSpec, "--pion", frZeroW]).status,
      1,
      "zero-width focus ring must fail"
    );
    assert.equal(
      runNode(compareBin, ["--scenarios", frSpec, "--pion", frZeroA]).status,
      1,
      "transparent focus ring must fail"
    );
    assert.equal(
      runNode(compareBin, ["--scenarios", frSpec, "--pion", frOk, "--baseline", frOk])
        .status,
      0,
      "positive width and alpha focus ring must pass"
    );

    // 10. Matching positive case must exit 0
    fs.writeFileSync(jPath, JSON.stringify(mkRun("js", 16, 32, 1, 100)));
    fs.writeFileSync(bPath, JSON.stringify(mkRun("pion", 16, 32, 1, 100)));
    const rOk = runNode(compareBin, [
      "--scenarios",
      sp,
      "--pion",
      pPath,
      "--js",
      jPath,
      "--baseline",
      bPath,
    ]);
    assert.equal(rOk.status, 0, "matching positive case must pass");
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test("dual-engine comparison rejects incomplete or divergent observations", () => {
  const tmp = makeTempDir();
  try {
    const write = (name, value) => {
      const file = path.join(tmp, name);
      fs.writeFileSync(file, JSON.stringify(value));
      return file;
    };
    const spec = write("scenario.json", {
      v: 1,
      id: "focus.ring",
      env: { viewport: [100, 100] },
      reducedMotionCheck: true,
      steps: [
        {
          op: "check",
          id: "settled",
          nodes: ["focused.active", "task.chip", "hover.card", "panel"],
          expect: { focusActive: true, focusRingVisible: true, anchorMaxDeltaPx: 1 },
        },
      ],
    });
    const report = (engine) => {
      const run = mkFr(4, 0.14, engine);
      const cp = run.scenarios[0].checkpoints[0];
      cp.id = "settled";
      const anchor = { x: 16, y: 10, w: 24, h: 20, visible: true };
      cp.l1["task.chip"] = { ...anchor };
      cp.l1["hover.card"] = { ...anchor, y: 40 };
      cp.l1.panel = { ...anchor, visible: false };
      cp.l2 =
        engine === "js"
          ? { framesRecorded: 5, reducedMotionFrames: 1 }
          : { ...cp.l2, reducedMotion1FrameOk: true };
      return run;
    };
    const compare = (pion, js) =>
      runNode(compareBin, [
        "--scenarios",
        spec,
        "--pion",
        write("pion.json", pion),
        "--js",
        write("js.json", js),
      ]);
    assert.equal(compare(report("pion"), report("js")).status, 0);

    const cases = [
      [
        "route diff",
        (cp) => {
          cp.l0.route = "tasks";
        },
      ],
      [
        "missing route",
        (cp) => {
          delete cp.l0.route;
        },
      ],
      [
        "panel vis",
        (cp) => {
          cp.l1.panel.visible = true;
        },
      ],
      [
        "missing or invalid panel",
        (cp) => {
          delete cp.l1.panel;
        },
      ],
      [
        "missing or invalid focused.active",
        (cp) => {
          delete cp.l1["focused.active"];
        },
      ],
      [
        "focus ring check failed",
        (cp) => {
          cp.l1["focused.active"].ringWidth = 0;
        },
      ],
      [
        "focus ring check failed",
        (cp) => {
          cp.l1["focused.active"].ringAlpha = 0;
        },
      ],
      [
        "anchor outside viewport",
        (cp) => {
          cp.l1["hover.card"].y = 90;
        },
      ],
      [
        "t_ms diff",
        (cp) => {
          cp.t_ms += 16;
          cp.l2.framesRecorded += 1;
        },
      ],
      [
        "frame count does not match time",
        (cp) => {
          delete cp.l2.framesRecorded;
        },
      ],
      [
        "reducedMotion 1-frame failed",
        (cp) => {
          cp.l2.reducedMotionFrames = 2;
        },
      ],
    ];
    const fails = (pion, js, message) => {
      const { status, out } = compare(pion, js);
      assert.equal(status, 1, message);
      assert.ok(
        out.failures.some(({ msg }) => msg === message),
        JSON.stringify(out)
      );
    };
    for (const [message, mutate] of cases) {
      const js = report("js");
      mutate(js.scenarios[0].checkpoints[0]);
      fails(report("pion"), js, message);
    }
    const missingCheckpoint = report("js");
    missingCheckpoint.scenarios[0].checkpoints = [];
    fails(report("pion"), missingCheckpoint, "missing checkpoint");
    fails(report("pion"), { engine: "js", scenarios: [] }, "missing js run");
    for (const field of ["scrollFaults", "fanoutFaults"]) {
      const pion = report("pion");
      const { l2 } = pion.scenarios[0].checkpoints[0];
      delete l2[field];
      fails(pion, report("js"), "scroll/fanout fault");
      l2[field] = 0.5;
      fails(pion, report("js"), "scroll/fanout fault");
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test("visual.mjs fails closed on empty or out-of-bounds ROI", () => {
  const tmp = makeTempDir();
  try {
    const sig = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
    const ih = Buffer.alloc(13);
    ih.writeUInt32BE(4, 0);
    ih.writeUInt32BE(4, 4);
    ih.set([8, 6], 8);
    const png = Buffer.concat([
      sig,
      pngChunk("IHDR", ih),
      pngChunk("IDAT", zlib.deflateSync(Buffer.alloc(4 * 17))),
      pngChunk("IEND", Buffer.alloc(0)),
    ]);
    const a = path.join(tmp, "a.png");
    fs.writeFileSync(a, png);

    assert.equal(
      runNode(visualBin, ["roi", a, a, "--roi", "0,0,0,4"]).status,
      1,
      "empty ROI must fail"
    );
    assert.equal(
      runNode(visualBin, ["roi", a, a, "--roi", "2,2,4,4"]).status,
      1,
      "OOB ROI must fail"
    );
    assert.equal(
      runNode(visualBin, ["roi", a, a, "--roi", "0,0,4,4", "--max-ulp", "invalid"])
        .status,
      1,
      "invalid --max-ulp must fail"
    );
    assert.equal(
      runNode(visualBin, ["roi", a, a, "--roi", "0.5,0,2,2"]).status,
      1,
      "decimal ROI must fail"
    );
    assert.equal(
      runNode(visualBin, ["roi", a, a, "--roi", "0,0,4,4"]).status,
      0,
      "valid ROI must pass"
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

for (const [name, delta] of Object.entries({
  "x drift": { x: 108 },
  "y drift": { y: 18 },
  "card width": { w: 192 },
  "menu height": { h: 28 },
  "outside viewport": { x: 600 },
  "sidebar conversation": { sidebarConversationOpen: true },
})) {
  test(`compare rejects ${name}`, () => {
    const tmp = makeTempDir();
    try {
      const write = (file, data) => {
        const p = path.join(tmp, file);
        fs.writeFileSync(p, JSON.stringify(data));
        return p;
      };
      const spec = write("spec.json", {
        v: 1,
        id: "demo.case",
        env: { viewport: [800, 600] },
        steps: ["c1", "c2"].map((id) => ({
          op: "check",
          id,
          nodes: ["n1"],
          expect: { sidebarConversationOpen: false },
        })),
      });
      const run = (engine, changes = {}) => {
        const report = mkRun(engine, 16, 32, 1, 100, { w: 320 });
        for (const cp of report.scenarios[0].checkpoints) {
          cp.l0.sidebarConversationOpen = changes.sidebarConversationOpen ?? false;
          Object.assign(cp.l1.n1, { h: 32 }, changes);
        }
        return write(engine + ".json", report);
      };
      const args = ["--scenarios", spec, "--pion", run("pion")];
      const compare = () => runNode(compareBin, [...args, "--js", run("js", delta)]);
      assert.equal(runNode(compareBin, [...args, "--js", run("js")]).status, 0);
      if (delta.x === 600) {
        run("pion", delta);
        assert.equal(runNode(compareBin, args).status, 1);
      }
      assert.equal(compare().status, 1);
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });
}

test("knownDelta checks signed residuals and raw viewport bounds", () => {
  const tmp = makeTempDir();
  try {
    const write = (file, data) => {
      const p = path.join(tmp, file);
      fs.writeFileSync(p, JSON.stringify(data));
      return p;
    };
    const check = (y, reason = "single-row header", dy = -32, jsY = 100) => {
      const spec = write("s.json", {
        v: 1,
        id: "demo.case",
        env: { viewport: [800, 600] },
        steps: ["c1", "c2"].map((id) => ({
          op: "check",
          id,
          nodes: ["n1"],
          knownDelta: { dy, reason },
        })),
      });
      const report = (engine, top) => {
        const r = mkRun(engine, 16, 32, 1, 100);
        for (const cp of r.scenarios[0].checkpoints) cp.l1.n1.y = top;
        return write(engine + ".json", r);
      };
      return runNode(compareBin, [
        "--scenarios",
        spec,
        "--pion",
        report("pion", y),
        "--js",
        report("js", y < 0 ? 31 : jsY),
      ]).status;
    };
    assert.equal(check(68), 0);
    assert.equal(check(70), 0);
    assert.equal(check(65), 1);
    assert.equal(check(64), 1);
    assert.equal(check(100), 1);
    assert.equal(check(-1), 1);
    assert.equal(check(68, ""), 1);
    assert.equal(check(52, "one header", -48), 0);
    assert.equal(check(68, "oversized offset", -400, 468), 1);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
