// A device is named by a Mac's Computer Name as the person set it, else by its host name without the `.local` suffix.
import assert from "node:assert/strict";
import { test } from "node:test";
import { machineName } from "../../src/connector/system-info.ts";

test("machineName keeps a Computer Name as set", () => {
  assert.equal(machineName("Studio.local", "192.168.0.17"), "Studio.local");
});

test("machineName falls back to the host name without .local", () => {
  assert.equal(machineName("", "studio.local"), "studio");
  assert.equal(machineName("", "build-box"), "build-box");
});
