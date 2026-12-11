import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  casKeyFiles,
  formatIndex,
  isBinEntryKey,
  parseIndex,
  trimCas,
} from "./trim-cas.mjs";

function mkCas() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "trim-cas-test-"));
  for (const b of ["bin", "testbin", "testmeta", "obj", "sig", "ssa", "usig", "benchbin", "rt"]) {
    fs.mkdirSync(path.join(dir, b));
  }
  return dir;
}

function putFile(dir, bucket, rel, bytes) {
  const p = path.join(dir, bucket, rel);
  fs.writeFileSync(p, Buffer.alloc(bytes));
  return p;
}

test("isBinEntryKey matches pionc cas_is_bin_entry_key", () => {
  assert.equal(isBinEntryKey("testbin:abc"), true);
  assert.equal(isBinEntryKey("nativebin:abc"), true);
  assert.equal(isBinEntryKey("wasmbin:abc"), true);
  assert.equal(isBinEntryKey("benchbin:abc"), true);
  assert.equal(isBinEntryKey("testbin:abc.o"), false);
  assert.equal(isBinEntryKey("benchbin:abc.o"), false);
  assert.equal(isBinEntryKey("testmeta:abc"), false);
  assert.equal(isBinEntryKey("usig:abc"), false);
  assert.equal(isBinEntryKey("abc123"), false);
});

test("trimCas enforces bin and non-bin budgets independently in LRU order", () => {
  const dir = mkCas();
  try {
    const oldBin = putFile(dir, "testbin", "b1", 100);
    const newBin = putFile(dir, "testbin", "b2", 100);
    const oldObj = putFile(dir, "obj", "o1.o", 150);
    const oldSig = putFile(dir, "sig", "o1.pionsig", 10);
    const midTestObj = putFile(dir, "testbin", "t1.o", 150);
    const newObj = putFile(dir, "obj", "o2.o", 150);

    const entries = [
      { key: "testbin:b1", bytes: 100, lastAccessMs: 1000 },
      { key: "testbin:b2", bytes: 100, lastAccessMs: 2000 },
      { key: "o1", bytes: 160, lastAccessMs: 1000 },
      { key: "testbin:t1.o", bytes: 150, lastAccessMs: 1500 },
      { key: "o2", bytes: 150, lastAccessMs: 2000 },
    ];
    fs.writeFileSync(path.join(dir, "index.tsv"), formatIndex(entries), "utf8");

    const res = trimCas(dir, {
      binMaxBytes: 120,
      nonBinMaxBytes: 310,
      protectSinceMs: 1900,
    });

    assert.equal(res.missing, false);
    assert.equal(res.bin.evictedCount, 1);
    assert.equal(res.bin.afterBytes, 100);
    assert.equal(res.nonBin.evictedCount, 1);
    assert.equal(res.nonBin.afterBytes, 300);

    assert.equal(fs.existsSync(oldBin), false);
    assert.equal(fs.existsSync(newBin), true);
    assert.equal(fs.existsSync(oldObj), false);
    assert.equal(fs.existsSync(oldSig), false);
    assert.equal(fs.existsSync(midTestObj), true);
    assert.equal(fs.existsSync(newObj), true);

    const remaining = parseIndex(fs.readFileSync(path.join(dir, "index.tsv"), "utf8"));
    assert.deepEqual(
      remaining.map((e) => e.key).sort(),
      ["o2", "testbin:b2", "testbin:t1.o"],
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("trimCas never evicts entries touched at or after protectSinceMs", () => {
  const dir = mkCas();
  try {
    const p1 = putFile(dir, "testbin", "live1", 200);
    const p2 = putFile(dir, "testbin", "live2", 200);
    fs.writeFileSync(
      path.join(dir, "index.tsv"),
      formatIndex([
        { key: "testbin:live1", bytes: 200, lastAccessMs: 5000 },
        { key: "testbin:live2", bytes: 200, lastAccessMs: 5100 },
      ]),
      "utf8",
    );

    const res = trimCas(dir, {
      binMaxBytes: 100,
      nonBinMaxBytes: 100,
      protectSinceMs: 5000,
    });

    assert.equal(res.bin.evictedCount, 0);
    assert.equal(fs.existsSync(p1), true);
    assert.equal(fs.existsSync(p2), true);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("trimCas aborts on unsafe keys and symlinked buckets without unlinking", () => {
  assert.deepEqual(casKeyFiles("../escape"), []);
  assert.deepEqual(casKeyFiles("testbin:../escape"), []);
  assert.deepEqual(casKeyFiles("testbin:a/b"), []);

  const dir = mkCas();
  const outside = fs.mkdtempSync(path.join(os.tmpdir(), "trim-cas-outside-"));
  try {
    const victim = path.join(outside, "keep");
    fs.writeFileSync(victim, "do-not-delete");
    fs.rmSync(path.join(dir, "testbin"), { recursive: true, force: true });
    fs.symlinkSync(outside, path.join(dir, "testbin"));

    const originalIndex = formatIndex([{ key: "testbin:keep", bytes: 200, lastAccessMs: 100 }]);
    fs.writeFileSync(path.join(dir, "index.tsv"), originalIndex, "utf8");

    assert.throws(
      () => trimCas(dir, { binMaxBytes: 50, nonBinMaxBytes: 50 }),
      /invalid CAS bucket/,
    );
    assert.equal(fs.existsSync(victim), true);
    assert.equal(fs.readFileSync(path.join(dir, "index.tsv"), "utf8"), originalIndex);

    const unsafeIndex = formatIndex([{ key: "testbin:../escape", bytes: 200, lastAccessMs: 100 }]);
    fs.writeFileSync(path.join(dir, "index.tsv"), unsafeIndex, "utf8");
    assert.throws(
      () => trimCas(dir, { binMaxBytes: 50, nonBinMaxBytes: 50 }),
      /unsafe CAS key/,
    );
    assert.equal(fs.readFileSync(path.join(dir, "index.tsv"), "utf8"), unsafeIndex);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
    fs.rmSync(outside, { recursive: true, force: true });
  }
});

test("trimCas aborts on partial multi-file key deletion failure without evicting newer entries", () => {
  const dir = mkCas();
  try {
    // o1 has sig/o1.pionsig (deletable) followed by obj/o1.o (directory -> unlinkSync fails).
    const o1Sig = putFile(dir, "sig", "o1.pionsig", 10);
    const o1ObjDir = path.join(dir, "obj", "o1.o");
    fs.mkdirSync(o1ObjDir);
    const newerObj = putFile(dir, "obj", "o2.o", 150);

    const originalIndex = formatIndex([
      { key: "o1", bytes: 160, lastAccessMs: 1000 },
      { key: "o2", bytes: 150, lastAccessMs: 2000 },
    ]);
    fs.writeFileSync(path.join(dir, "index.tsv"), originalIndex, "utf8");

    assert.throws(() =>
      trimCas(dir, { binMaxBytes: 1000, nonBinMaxBytes: 150, protectSinceMs: 5000 }),
    );
    assert.equal(fs.existsSync(o1Sig), false);
    assert.equal(fs.existsSync(o1ObjDir), true);
    assert.equal(fs.existsSync(newerObj), true);
    assert.equal(fs.readFileSync(path.join(dir, "index.tsv"), "utf8"), originalIndex);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("trimCas throws when publishing the updated index.tsv fails", () => {
  const dir = mkCas();
  try {
    putFile(dir, "obj", "o1.o", 200);
    putFile(dir, "obj", "o2.o", 100);
    const originalIndex = formatIndex([
      { key: "o1", bytes: 200, lastAccessMs: 1000 },
      { key: "o2", bytes: 100, lastAccessMs: 2000 },
    ]);
    fs.writeFileSync(path.join(dir, "index.tsv"), originalIndex, "utf8");
    // Pre-create tmp path as a directory so writeFileSync fails deterministically (even as root).
    fs.mkdirSync(path.join(dir, `index.tsv.trim.${process.pid}.tmp`));

    assert.throws(() => trimCas(dir, { binMaxBytes: 1000, nonBinMaxBytes: 150 }));
    assert.equal(fs.readFileSync(path.join(dir, "index.tsv"), "utf8"), originalIndex);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
