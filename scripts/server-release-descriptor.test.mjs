import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import {
  ARTIFACT_TARGETS,
  DESCRIPTOR_FILENAME,
  generateDescriptor,
  readDescriptor,
  selectArtifact,
  validateDescriptor,
  verifyBundledArtifacts,
} from "./lib/server-release-descriptor.mjs";

const BUILD_ID = "a".repeat(40);
const fixture = () => {
  const root = mkdtempSync(join(tmpdir(), "comma-release-descriptor-"));
  for (const target of ARTIFACT_TARGETS) {
    const directory = join(root, target.component, target.platform);
    mkdirSync(directory, { recursive: true });
    writeFileSync(join(directory, target.artifact), `${target.component}:${target.platform}:${target.artifact}\n`);
  }
  const descriptor = generateDescriptor({
    root,
    serverBuildId: BUILD_ID,
    agentVMMReleaseId: "agent-vmm-release-1",
    agentVMMLinuxReleaseId: "agent-vmm-linux-release-2",
    baseUrl: "https://comma-release.example/server-install-artifacts",
  });
  writeFileSync(join(root, DESCRIPTOR_FILENAME), `${JSON.stringify(descriptor)}\n`);
  return { root, descriptor };
};

test("canonical descriptor verifies exact bundled bytes and selects one target", () => {
  const { root, descriptor } = fixture();
  try {
    assert.deepEqual(verifyBundledArtifacts(root, readDescriptor(join(root, DESCRIPTOR_FILENAME))), descriptor);
    assert.equal(selectArtifact(descriptor, "agent-vmm-host", "darwin-arm64").component, "agent-vmm-host");
    assert.equal(selectArtifact(descriptor, "agent-vmm-host", "darwin-arm64").release_id, "agent-vmm-release-1");
    const linux = selectArtifact(descriptor, "agent-vmm-host", "linux-arm64");
    assert.equal(linux.artifact, "Agent-VMM-Host.tar.gz");
    assert.equal(linux.release_id, "agent-vmm-linux-release-2");
    const macOnly = { ...descriptor, artifacts: descriptor.artifacts.filter((entry) => entry.component !== linux.component || entry.platform !== linux.platform) };
    assert.equal(selectArtifact(macOnly, "agent-vmm-host", "darwin-arm64").release_id, "agent-vmm-release-1");
    assert.throws(() => selectArtifact(macOnly, "agent-vmm-host", "linux-arm64"), /no exact artifact/);
    assert.equal(selectArtifact(descriptor, "runner", "darwin-arm64").release_id, BUILD_ID);
    assert.equal(selectArtifact(descriptor, "runner-service-executor", "darwin-arm64").artifact, "bft-runner-service-executor");
    const userOnly = { ...descriptor, artifacts: descriptor.artifacts.filter((entry) => entry.component !== "runner-service-executor") };
    assert.doesNotThrow(() => validateDescriptor(userOnly));
    assert.deepEqual(verifyBundledArtifacts(root, userOnly), userOnly);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("reader fails closed on unknown fields, duplicates, malformed values, and mutable URLs", () => {
  const { root, descriptor } = fixture();
  try {
    const cases = [
      [() => ({ ...descriptor, channel: "stable" }), /unknown field channel/],
      [() => ({ ...descriptor, artifacts: [...descriptor.artifacts, descriptor.artifacts[0]] }), /duplicate artifact/],
      [() => ({ ...descriptor, artifacts: descriptor.artifacts.map((entry, index) => index ? entry : { ...entry, platform: "plan9-amd64" }) }), /unknown artifact/],
      [() => ({ ...descriptor, artifacts: descriptor.artifacts.map((entry, index) => index ? entry : { ...entry, source: entry.source.replace(`/releases/${BUILD_ID}/`, "/latest/") }) }), /immutable target URL/],
      [() => ({ ...descriptor, artifacts: descriptor.artifacts.map((entry, index) => index ? entry : { ...entry, size: 0 }) }), /invalid size/],
      [() => ({ ...descriptor, artifacts: descriptor.artifacts.map((entry, index) => index ? entry : { ...entry, sha256: "0" }) }), /invalid sha256/],
      [() => ({ ...descriptor, artifacts: descriptor.artifacts.map((entry, index) => index ? entry : { ...entry, release_id: "" }) }), /invalid release_id/],
    ];
    for (const [mutate, pattern] of cases) assert.throws(() => validateDescriptor(mutate()), pattern);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("bundled byte mutation is detected without consulting transport metadata", () => {
  const { root, descriptor } = fixture();
  try {
    const target = ARTIFACT_TARGETS[0];
    const path = join(root, target.component, target.platform, target.artifact);
    const original = readFileSync(path);
    writeFileSync(path, Buffer.from(original.map((byte) => byte ^ 1)));
    assert.throws(() => verifyBundledArtifacts(root, descriptor), /sha256 mismatch/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("missing descriptor and missing bundled artifact fail closed", () => {
  const { root, descriptor } = fixture();
  try {
    assert.throws(() => readDescriptor(join(root, "missing.json")), /cannot read release descriptor/);
    const target = ARTIFACT_TARGETS.at(-1);
    rmSync(join(root, target.component, target.platform, target.artifact));
    assert.throws(() => verifyBundledArtifacts(root, descriptor), /missing bundled artifact/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("bundled symlinks are rejected even when their target bytes match", () => {
  const { root, descriptor } = fixture();
  try {
    const target = ARTIFACT_TARGETS[0];
    const path = join(root, target.component, target.platform, target.artifact);
    const real = `${path}.real`;
    writeFileSync(real, readFileSync(path));
    rmSync(path);
    symlinkSync(real, path);
    assert.throws(() => verifyBundledArtifacts(root, descriptor), /not a regular file/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("descriptor symlinks are rejected", () => {
  const { root } = fixture();
  try {
    const path = join(root, DESCRIPTOR_FILENAME);
    const real = `${path}.real`;
    writeFileSync(real, readFileSync(path));
    rmSync(path);
    symlinkSync(real, path);
    assert.throws(() => readDescriptor(path), /bounded regular file/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("artifact directory symlinks cannot escape the workspace", () => {
  const { root, descriptor } = fixture();
  const outside = mkdtempSync(join(tmpdir(), "comma-release-outside-"));
  try {
    const target = ARTIFACT_TARGETS.at(-1);
    const platformDirectory = join(root, target.component, target.platform);
    const bytes = readFileSync(join(platformDirectory, target.artifact));
    rmSync(platformDirectory, { recursive: true });
    writeFileSync(join(outside, target.artifact), bytes);
    symlinkSync(outside, platformDirectory);
    assert.throws(() => verifyBundledArtifacts(root, descriptor), /escapes workspace/);
  } finally {
    rmSync(root, { recursive: true, force: true });
    rmSync(outside, { recursive: true, force: true });
  }
});

test("R2 publication creates new objects and refuses changed existing bytes", () => {
  const { root, descriptor } = fixture();
  const transport = join(root, "fake-r2");
  const fakeBin = join(root, "bin");
  const runnerTemp = join(root, "tmp");
  mkdirSync(fakeBin);
  mkdirSync(transport);
  mkdirSync(runnerTemp);
  const aws = join(fakeBin, "aws");
  writeFileSync(aws, `#!/bin/sh
set -eu
action=""
key=""
body=""
destination=""
checksum_mode=""
checksum_alg=""
checksum_sha256=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    head-object|get-object|put-object) action="$1" ;;
    --key) shift; key="$1" ;;
    --body) shift; body="$1" ;;
    --checksum-mode) shift; checksum_mode="$1" ;;
    --checksum-algorithm) shift; checksum_alg="$1" ;;
    --checksum-sha256) shift; checksum_sha256="$1" ;;
    --endpoint-url|--bucket|--if-none-match) shift ;;
    s3api) ;;
    *) destination="$1" ;;
  esac
  shift
done
object="$FAKE_R2_ROOT/$key"
# Records how many transfers run at the same time.
transfer() {
  touch "$FAKE_R2_INFLIGHT/$$"
  sleep 0.2
  ls "$FAKE_R2_INFLIGHT" | wc -l >> "$FAKE_R2_PEAKS"
  sleep 0.1
  rm "$FAKE_R2_INFLIGHT/$$"
}
sha256_b64() {
  node -e 'const fs=require("node:fs"),c=require("node:crypto");process.stdout.write(c.createHash("sha256").update(fs.readFileSync(process.argv[1])).digest("base64"));' "$1"
}
case "$action" in
  head-object)
    test -f "$object"
    transfer
    size="$(wc -c < "$object" | tr -d '[:space:]')"
    if [ "$checksum_mode" = "ENABLED" ] && [ "\${FAKE_R2_OMIT_CHECKSUM:-}" != "1" ]; then
      printf '{"ContentLength":%s,"ChecksumSHA256":"%s"}\n' "$size" "$(sha256_b64 "$object")"
    else
      printf '{"ContentLength":%s}\n' "$size"
    fi
    ;;
  get-object)
    [ -n "\${FAKE_R2_GET_LOG:-}" ] && echo "$key" >> "$FAKE_R2_GET_LOG"
    transfer
    cp "$object" "$destination"
    ;;
  put-object)
    test "$checksum_alg" = "SHA256"
    test "$checksum_sha256" = "$(sha256_b64 "$body")"
    transfer
    mkdir -p "$(dirname "$object")"
    test ! -e "$object"
    cp "$body" "$object"
    ;;
  *) exit 2 ;;
esac
`);
  chmodSync(aws, 0o755);
  const first = descriptor.artifacts[0];
  const file = new URL(first.source).pathname.split("/").at(-1);
  const key = join("server-install-artifacts", "releases", BUILD_ID, first.component, first.platform, file);
  const inflight = join(root, "inflight");
  const peaks = join(root, "peaks");
  mkdirSync(inflight);
  const peak = () => {
    const counts = readFileSync(peaks, "utf8").trim().split("\n").map(Number);
    rmSync(peaks);
    return Math.max(...counts);
  };
  try {
    const env = {
      ...process.env,
      PATH: `${fakeBin}:${process.env.PATH}`,
      RUNNER_TEMP: runnerTemp,
      PUBLISH_JOBS: "3",
      FAKE_R2_INFLIGHT: inflight,
      FAKE_R2_PEAKS: peaks,
      FAKE_R2_ROOT: transport,
      CLOUDFLARE_R2_ACCOUNT_ID: "test",
      CLOUDFLARE_R2_BUCKET: "test",
      AWS_ACCESS_KEY_ID: "test",
      AWS_SECRET_ACCESS_KEY: "test",
    };
    const descriptorPath = join(root, DESCRIPTOR_FILENAME);
    const escaped = structuredClone(descriptor);
    escaped.artifacts[0].source = escaped.artifacts[0].source.replace("/releases/", "/%2e%2e/releases/");
    writeFileSync(descriptorPath, JSON.stringify(escaped));
    const pathEscape = spawnSync("bash", [join(import.meta.dirname, "publish-server-install-artifacts.sh"), root], {
      encoding: "utf8",
      env,
    });
    assert.notEqual(pathEscape.status, 0);
    assert.match(pathEscape.stderr, /immutable target URL/);
    writeFileSync(descriptorPath, JSON.stringify(descriptor));

    const published = spawnSync("bash", [join(import.meta.dirname, "publish-server-install-artifacts.sh"), root], {
      encoding: "utf8",
      env,
    });
    assert.equal(published.status, 0, published.stderr);
    for (const entry of descriptor.artifacts) {
      const name = new URL(entry.source).pathname.split("/").at(-1);
      const object = join(transport, "server-install-artifacts", "releases", BUILD_ID, entry.component, entry.platform, name);
      assert.equal(createHash("sha256").update(readFileSync(object)).digest("hex"), entry.sha256);
    }
    assert.equal(peak(), 3, "uploads run three at a time");

    // Existing objects with matching SHA-256 checksum are verified via HEAD without GET.
    const getLog = join(root, "get.log");
    const envWithGetLog = { ...env, FAKE_R2_GET_LOG: getLog };
    const again = spawnSync("bash", [join(import.meta.dirname, "publish-server-install-artifacts.sh"), root], {
      encoding: "utf8",
      env: envWithGetLog,
    });
    assert.equal(again.status, 0, again.stderr);
    assert.equal(peak(), 3, "checks run three at a time");
    assert.throws(() => readFileSync(getLog, "utf8"), { code: "ENOENT" }, "HEAD checksum hit skips get-object");

    writeFileSync(join(transport, key), "transport was mutated\n");
    const changed = spawnSync("bash", [join(import.meta.dirname, "publish-server-install-artifacts.sh"), root], {
      encoding: "utf8",
      env: envWithGetLog,
    });
    assert.notEqual(changed.status, 0);
    assert.match(changed.stderr, /immutable R2 object differs/);
    assert.equal(peak(), 3, "the other objects are still checked");
    assert.throws(() => readFileSync(getLog, "utf8"), { code: "ENOENT" }, "HEAD checksum mismatch fails without get-object");

    // Legacy objects without ChecksumSHA256 still fall back to GET and SHA-256 verification.
    const legacy = spawnSync("bash", [join(import.meta.dirname, "publish-server-install-artifacts.sh"), root], {
      encoding: "utf8",
      env: { ...envWithGetLog, FAKE_R2_OMIT_CHECKSUM: "1" },
    });
    assert.notEqual(legacy.status, 0);
    assert.match(legacy.stderr, /immutable R2 object differs/);
    assert.equal(peak(), 3, "legacy fallback checks run three at a time");
    assert.ok(readFileSync(getLog, "utf8").trim().split("\n").length >= 1, "legacy fallback calls get-object");
    assert.deepEqual(readdirSync(runnerTemp), [], "downloaded objects are removed");

  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
