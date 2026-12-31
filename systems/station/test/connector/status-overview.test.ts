import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import {
  AuthError,
  makeStatusWriter,
  resolveOverviewConnectorState,
  type BuildInfo,
  type ConnectorStatusFile,
} from "../../src/connector/status.ts";
import { tempDir } from "./support/temp.ts";

const buildInfo: BuildInfo = {
  component: "comma-station",
  version: "0.1.0",
  release_id: "test",
  commit: "",
  built_at: "",
  goos: "darwin",
  goarch: "arm64",
  go_version: "node",
};

test("makeStatusWriter keeps auth_required latched across transient connecting/reconnecting retries until renewed or connected", () => {
  const dir = tempDir();
  const statusPath = join(dir, "device.json.status.json");
  let now = 1_700_000_000;
  const writer = makeStatusWriter({
    path: statusPath,
    server: "https://api.comma.test",
    scope: () => "",
    identity: () => ({ runId: "", deviceId: "dev_1", connectorId: "conn_1" }),
    build: () => buildInfo,
    nowSeconds: () => ++now,
  });
  const readStatus = () => JSON.parse(readFileSync(statusPath, "utf8")) as ConnectorStatusFile;

  writer.writeStatus("starting", "", null);
  writer.writeStatus("auth_required", "", new AuthError(403, "revoked"), 2_000);
  assert.equal(readStatus().state, "auth_required");
  assert.equal(readStatus().last_error_class, "auth");
  assert.match(readStatus().last_error_message ?? "", /403/);

  // Next retry dials ("connecting") and hits a proxy ECONNRESET ("reconnecting"): auth_required must not be erased.
  writer.writeStatus("connecting", "https://api.comma.test", null);
  assert.equal(readStatus().state, "auth_required");
  assert.equal(readStatus().last_error_class, "auth");
  assert.equal(readStatus().reconnect_backoff_seconds, undefined);

  const resetErr = Object.assign(new Error("read ECONNRESET"), { code: "ECONNRESET" });
  writer.writeStatus("reconnecting", "", resetErr, 4_000);
  assert.equal(readStatus().state, "auth_required");
  assert.equal(readStatus().last_error_class, "auth");
  assert.match(readStatus().last_error_message ?? "", /403/);
  assert.equal(readStatus().consecutive_failures, 2);
  assert.equal(readStatus().reconnect_backoff_seconds, 4);

  // In-place credential renewal clears the auth latch so normal connecting/reconnecting states resume.
  writer.clearAuthLatch();
  writer.writeStatus("connecting", "https://api.comma.test", null);
  assert.equal(readStatus().state, "connecting");
  writer.writeStatus("reconnecting", "", resetErr, 1_000);
  assert.equal(readStatus().state, "reconnecting");
  assert.equal(readStatus().last_error_class, "server");

  // Re-latching and then succeeding ("connected") clears auth_required and error fields.
  writer.writeStatus("auth_required", "", new AuthError(401, "expired"), 1_000);
  assert.equal(readStatus().state, "auth_required");
  writer.writeStatus("connected", "https://api.comma.test", null);
  assert.equal(readStatus().state, "connected");
  assert.equal(readStatus().last_error_class, undefined);
  assert.equal(readStatus().last_error_message, undefined);
});

test("resolveOverviewConnectorState reports auth_required for scoped salix:<id> and enrolled device.json instances", () => {
  const dataDir = tempDir();
  const instancesDir = join(dataDir, "connector", "instances");
  mkdirSync(instancesDir, { recursive: true });

  writeFileSync(join(instancesDir, "device.json"), JSON.stringify({ connector: { connector_token: "secret" } }));
  writeFileSync(
    join(instancesDir, "device.json.status.json"),
    JSON.stringify({ state: "auth_required", last_error_class: "auth", last_error_message: "403" }),
  );
  assert.equal(resolveOverviewConnectorState(dataDir, null), "auth_required");
  assert.equal(resolveOverviewConnectorState(dataDir, "salix:device"), "auth_required");
  assert.equal(resolveOverviewConnectorState(dataDir, "salix:ws-other"), null);
  assert.equal(resolveOverviewConnectorState(dataDir, "salix:../device"), null);

  writeFileSync(join(instancesDir, "ws-1.json"), JSON.stringify({ connector: { connector_token: "ok" } }));
  writeFileSync(join(instancesDir, "ws-1.json.status.json"), JSON.stringify({ state: "connected" }));
  assert.equal(resolveOverviewConnectorState(dataDir, "salix:ws-1"), null);
});
