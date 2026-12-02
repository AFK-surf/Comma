import { setDefaultTimeout, test } from "bun:test";
import { rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createBucketArgs, MINIO_IMAGE } from "../helpers/minio.ts";
import { releasePorts, reservePort } from "../helpers/ports.ts";
import { stationConnector } from "../helpers/station.ts";

// Builds and subprocesses here take longer than the five-second default.
setDefaultTimeout(30 * 60_000);

const SALIX_ROOT = new URL("../..", import.meta.url).pathname;
const DEFAULT_TIMEOUT_MS = 180_000;
const PAYLOAD_MB = Number(process.env.SALIX_E2E_PAYLOAD_MB ?? "100");
const E2E_PERF_FACTOR = positiveNumber(process.env.E2E_PERF_FACTOR, 1);
const NODE_GC_ALLOWANCE_KB = 64 * 1024;

test("large-file streaming transfer stays bounded without whole-file buffering", async () => {
  const id = crypto.randomUUID().slice(0, 8);
  const minioName = `salix-e2e-minio-${id}`;
  const bucket = `salix-e2e-${id}`;
  const minioPort = reservePort();
  const httpPort = reservePort();
  const transferPort = reservePort();
  const peerHttpPort = reservePort();
  const peerTransferPort = reservePort();
  let salixConfigPath: string | undefined;
  const station = await stationConnector();

  minioPort.release();
  await run("docker", [
    "run",
    "-d",
    "--rm",
    "--name",
    minioName,
    "-p",
    `${minioPort.port}:9000`,
    "-e",
    "MINIO_ROOT_USER=minioadmin",
    "-e",
    "MINIO_ROOT_PASSWORD=minioadmin",
    MINIO_IMAGE,
    "server",
    "/data",
  ]);

  try {
    const endpoint = `http://127.0.0.1:${minioPort.port}`;
    await waitForMinio(endpoint);
    await createBucket(minioName, bucket);
    salixConfigPath = await writeSalixConfig(endpoint, bucket);

    releasePorts(httpPort, transferPort, peerHttpPort, peerTransferPort);
    const output = await run(
      "elixir",
      [
        "--name",
        `salix_e2e_main_${id}@127.0.0.1`,
        "--cookie",
        "salix_e2e_cookie",
        "-S",
        "mix",
        "run",
        "scripts/streaming_copy_memory_demo.exs",
      ],
      {
        cwd: SALIX_ROOT,
        timeoutMs: DEFAULT_TIMEOUT_MS * E2E_PERF_FACTOR,
        env: {
          ...process.env,
          PATH: pathWithAsdf(),
          MIX_ENV: "test",
          SALIX_CONFIG_PATH: salixConfigPath,
          SALIX_API_TOKEN: "test-token",
          SALIX_HTTP_PORT: String(httpPort.port),
          SALIX_TRANSFER_PORT: String(transferPort.port),
          SALIX_S3_ENDPOINT: endpoint,
          SALIX_S3_ACCESS_KEY_ID: "minioadmin",
          SALIX_S3_SECRET_ACCESS_KEY: "minioadmin",
          SALIX_S3_REGION: "us-east-1",
          SALIX_S3_BUCKET: bucket,
          AWS_ACCESS_KEY_ID: "minioadmin",
          AWS_SECRET_ACCESS_KEY: "minioadmin",
          AWS_DEFAULT_REGION: "us-east-1",
          SALIX_STREAM_COPY_SIZE_MB: String(PAYLOAD_MB),
          SALIX_E2E_PEER_HTTP_PORT: String(peerHttpPort.port),
          SALIX_E2E_PEER_TRANSFER_PORT: String(peerTransferPort.port),
          STATION_CONNECTOR_BIN: station.bin,
        },
      },
    );

    assertIncludes(output.combined, "STREAMING_COPY_MEMORY_DEMO: PASS");
    assertIncludes(output.combined, `size=${PAYLOAD_MB * 1024 * 1024}`);

    const vfsToConnector = parseMetrics(output.combined, "vfs_to_connector");
    const remoteToRemoteSame = parseMetrics(
      output.combined,
      "remote_to_remote_same_connector",
    );
    const remoteToRemoteDifferent = parseMetrics(
      output.combined,
      "remote_to_remote_different_connectors",
    );
    const connectorToVfs = parseMetrics(output.combined, "connector_to_vfs");
    const remoteToRemoteCrossNode = parseMetrics(
      output.combined,
      "remote_to_remote_cross_node",
    );
    const remoteToRemoteCrossNodeReverse = parseMetrics(
      output.combined,
      "remote_to_remote_cross_node_reverse",
    );
    const payloadBytes = PAYLOAD_MB * 1024 * 1024;
    // Each Node station's RSS also holds chunks already written and not yet
    // collected: Node frees external buffers in batches, once about 64 MiB
    // of them accumulate, whatever the file size. Buffering the whole file
    // would add the payload on top of that, so each station is bounded by one
    // allowance plus half the payload, and a leg streaming between two
    // distinct stations (sender and receiver) gets one allowance per active
    // station in the summed RSS check while still bounding every individual
    // station to a single allowance.
    const singleConnectorRssLimitKb = PAYLOAD_MB * 512 + NODE_GC_ALLOWANCE_KB;
    const twoConnectorRssLimitKb = PAYLOAD_MB * 512 + 2 * NODE_GC_ALLOWANCE_KB;
    for (const line of output.combined.split("\n")) {
      if (line.includes("connector_rss_delta_kb=")) console.log(line);
    }
    // A healthy local run usually completes this 100MB multi-leg streaming
    // flow in well under 30s. If it runs longer than that, investigate stream
    // backpressure/deadlock bugs before increasing timeouts.
    // CI runners can briefly throttle Docker/MinIO I/O; this test's primary
    // contract is bounded memory use, with duration kept only as a broad
    // streaming-regression guard.
    const maxCopyDurationMs = 90_000 * E2E_PERF_FACTOR;

    assertLessThan(
      vfsToConnector.beamDelta,
      payloadBytes / 2,
      "VFS→connector BEAM delta",
    );
    assertLessThan(
      remoteToRemoteSame.beamDelta,
      payloadBytes / 2,
      "remote→remote same-connector BEAM delta",
    );
    assertLessThan(
      remoteToRemoteDifferent.beamDelta,
      payloadBytes / 2,
      "remote→remote different-connectors BEAM delta",
    );
    assertLessThan(
      connectorToVfs.beamDelta,
      payloadBytes / 2,
      "connector→VFS BEAM delta",
    );
    assertLessThan(
      remoteToRemoteCrossNode.beamDelta,
      payloadBytes / 2,
      "remote→remote cross-node BEAM delta",
    );
    assertLessThan(
      remoteToRemoteCrossNodeReverse.beamDelta,
      payloadBytes / 2,
      "remote→remote cross-node reverse BEAM delta",
    );
    assertLessThan(
      vfsToConnector.connectorRssDeltaKb,
      singleConnectorRssLimitKb,
      "VFS→connector RSS delta",
    );
    assertLessThan(
      vfsToConnector.connectorRssMaxDeltaKb,
      singleConnectorRssLimitKb,
      "VFS→connector per-connector RSS delta",
    );
    assertLessThan(
      remoteToRemoteSame.connectorRssDeltaKb,
      singleConnectorRssLimitKb,
      "remote→remote same-connector RSS delta",
    );
    assertLessThan(
      remoteToRemoteSame.connectorRssMaxDeltaKb,
      singleConnectorRssLimitKb,
      "remote→remote same-connector per-connector RSS delta",
    );
    assertLessThan(
      remoteToRemoteDifferent.connectorRssDeltaKb,
      twoConnectorRssLimitKb,
      "remote→remote different-connectors RSS delta",
    );
    assertLessThan(
      remoteToRemoteDifferent.connectorRssMaxDeltaKb,
      singleConnectorRssLimitKb,
      "remote→remote different-connectors per-connector RSS delta",
    );
    assertLessThan(
      connectorToVfs.connectorRssDeltaKb,
      singleConnectorRssLimitKb,
      "connector→VFS RSS delta",
    );
    assertLessThan(
      connectorToVfs.connectorRssMaxDeltaKb,
      singleConnectorRssLimitKb,
      "connector→VFS per-connector RSS delta",
    );
    assertLessThan(
      remoteToRemoteCrossNode.connectorRssDeltaKb,
      twoConnectorRssLimitKb,
      "remote→remote cross-node RSS delta",
    );
    assertLessThan(
      remoteToRemoteCrossNode.connectorRssMaxDeltaKb,
      singleConnectorRssLimitKb,
      "remote→remote cross-node per-connector RSS delta",
    );
    assertLessThan(
      remoteToRemoteCrossNodeReverse.connectorRssDeltaKb,
      twoConnectorRssLimitKb,
      "remote→remote cross-node reverse RSS delta",
    );
    assertLessThan(
      remoteToRemoteCrossNodeReverse.connectorRssMaxDeltaKb,
      singleConnectorRssLimitKb,
      "remote→remote cross-node reverse per-connector RSS delta",
    );

    for (const label of [
      "vfs_to_connector",
      "remote_to_remote_same_connector",
      "remote_to_remote_different_connectors",
      "remote_to_remote_cross_node",
      "remote_to_remote_cross_node_reverse",
      "connector_to_vfs",
    ]) {
      assertLessThan(
        parseDuration(output.combined, label),
        maxCopyDurationMs,
        `${label} duration`,
      );
    }
  } finally {
    if (salixConfigPath) await rm(salixConfigPath).catch(() => {});
    await station.cleanup();
    await run("docker", ["rm", "-f", minioName], { allowFailure: true });
    releasePorts(
      minioPort,
      httpPort,
      transferPort,
      peerHttpPort,
      peerTransferPort,
    );
  }
});

type RunOptions = {
  cwd?: string;
  env?: Record<string, string | undefined>;
  timeoutMs?: number;
  allowFailure?: boolean;
};

async function run(command: string, args: string[], opts: RunOptions = {}) {
  const child = Bun.spawn([command, ...args], {
    cwd: opts.cwd,
    env: { ...process.env, ...opts.env },
    stdout: "pipe",
    stderr: "pipe",
  });

  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    try {
      child.kill("SIGTERM");
    } catch {
      // Already exited.
    }
  }, opts.timeoutMs ?? 60_000);

  const [stdout, stderr, code] = await Promise.all([
    new Response(child.stdout).text(),
    new Response(child.stderr).text(),
    child.exited,
  ]);
  clearTimeout(timer);

  const combined = stdout + stderr;

  if ((code !== 0 || timedOut) && !opts.allowFailure) {
    throw new Error(
      [
        `command failed: ${command} ${args.join(" ")}`,
        `code=${code} timedOut=${timedOut}`,
        combined,
      ].join("\n"),
    );
  }

  return { success: code === 0, code, stdout, stderr, combined };
}

async function writeSalixConfig(endpoint: string, bucket: string) {
  const path = join(tmpdir(), `salix-e2e-config-${bucket}.json`);

  await writeFile(
    path,
    JSON.stringify({
      storage: {
        endpoint,
        region: "us-east-1",
        bucket,
        access_key_id: "minioadmin",
        secret_access_key: "minioadmin",
      },
    }),
  );

  return path;
}

async function waitForMinio(endpoint: string) {
  for (let i = 0; i < 120; i++) {
    try {
      const response = await fetch(`${endpoint}/minio/health/live`, {
        signal: AbortSignal.timeout(1_000),
      });
      if (response.ok) return;
    } catch {
      // Retry below.
    }
    await delay(500);
  }

  throw new Error(`timed out waiting for MinIO at ${endpoint}`);
}

async function createBucket(containerName: string, bucket: string) {
  await run("docker", createBucketArgs(containerName, bucket));
}

function parseMetrics(output: string, label: string) {
  const escaped = label.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const regex = new RegExp(
    `${escaped}:.*?beam_delta=(\\d+).*?connector_rss_delta_kb=(\\d+).*?connector_rss_max_delta_kb=(\\d+)`,
  );
  const match = output.match(regex);
  if (!match) throw new Error(`missing metrics line for ${label}\n${output}`);
  return {
    beamDelta: Number(match[1]),
    connectorRssDeltaKb: Number(match[2]),
    connectorRssMaxDeltaKb: Number(match[3]),
  };
}

function parseDuration(output: string, label: string) {
  const escaped = label.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const regex = new RegExp(`${escaped}: duration_ms=(\\d+)`);
  const match = output.match(regex);
  if (!match) throw new Error(`missing duration line for ${label}\n${output}`);
  return Number(match[1]);
}

function positiveNumber(value: string | undefined, fallback: number) {
  if (value === undefined) return fallback;
  const parsed = Number(value);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : fallback;
}

function pathWithAsdf() {
  const path = process.env.PATH ?? "";
  const home = process.env.HOME;
  if (!home) return path;
  return `${home}/.asdf/shims:${path}`;
}

function assertIncludes(haystack: string, needle: string) {
  if (!haystack.includes(needle)) {
    throw new Error(
      `expected output to include ${JSON.stringify(needle)}\n${haystack}`,
    );
  }
}

function assertLessThan(actual: number, maxExclusive: number, label: string) {
  if (!(actual < maxExclusive)) {
    throw new Error(`${label} too high: ${actual} >= ${maxExclusive}`);
  }
}

function delay(ms: number) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}
