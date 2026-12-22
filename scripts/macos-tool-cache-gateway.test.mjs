import { test } from "node:test";
import assert from "node:assert/strict";
import {
  statSync,
  mkdtempSync,
  mkdirSync,
  writeFileSync,
  readFileSync,
  rmSync,
  existsSync,
  readdirSync,
  utimesSync,
  chmodSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { execFileSync } from "node:child_process";

test("runners on one LAN share tool caches through the Synchronicity gateway", async () => {
  const { createServer } = await import("node:http");
  const { execFile } = await import("node:child_process");
  const { promisify } = await import("node:util");
  const run = promisify(execFile);
  // The gateway serves one unified read view; each host writes its own view.
  let peerDuringLock;
  const requests = [];
  const objects = new Map();
  const puts = [];
  const s3BaseMs = Date.parse("2026-01-01T00:00:00.000Z");
  const server = createServer((req, res) => {
    const url = new URL(req.url, "http://gateway");
    const [, bucket, ...rest] = url.pathname.split("/");
    const key = rest.join("/");
    if (key.endsWith("/node-modules/fixture.tar")) {
      requests.push(bucket === "lock" ? `lock ${req.method}` : req.method);
      if (bucket === "lock" && req.method === "PUT") peerDuringLock?.();
    }
    if (req.method === "GET" && !key) {
      const prefix = url.searchParams.get("prefix");
      const listed = [...objects]
        .filter(([name]) => name.startsWith(prefix))
        .map(
          ([name, value]) =>
            `<Contents><Key>${name}</Key><LastModified>${value.at}</LastModified></Contents>`,
        );
      res.end(`<ListBucketResult>${listed.join("")}</ListBucketResult>`);
    } else if (req.method === "PUT") {
      const chunks = [];
      req.on("data", (chunk) => chunks.push(chunk));
      req.on("end", () => {
        puts.push(`${bucket}/${key}`);
        objects.set(key, {
          body: Buffer.concat(chunks),
          at: new Date(s3BaseMs + puts.length * 1000).toISOString(),
        });
        res.end();
      });
    } else if (req.method === "DELETE") {
      objects.delete(key);
      res.statusCode = 204;
      res.end();
    } else if (!objects.has(key)) {
      res.statusCode = 404;
      res.end();
    } else {
      res.end(req.method === "HEAD" ? undefined : objects.get(key).body);
    }
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const root = mkdtempSync(join(tmpdir(), "comma synch-"));
  try {
    const action = fileURLToPath(
      new URL("../.github/actions/setup-macos-cache/", import.meta.url),
    );
    // Where station-rust-cache.sh reads native.ts's TOOLCHAIN.
    const repository = fileURLToPath(new URL("..", import.meta.url));
    const workspace = join(root, "workspace");
    mkdirSync(join(workspace, "go"), { recursive: true });
    writeFileSync(join(workspace, "go", "go.mod"), "module x\n\ngo 1.25.3\n");
    const hosts = ["host a", "host b", "host c"].map((name) => {
      const shared = join(root, name, "cache");
      mkdirSync(join(shared, "synch"), { recursive: true });
      writeFileSync(
        join(shared, "synch", "s3.env"),
        [
          `SYNCH_S3_ENDPOINT=http://127.0.0.1:${server.address().port}`,
          "SYNCH_S3_ACCESS_KEY=ci-vm",
          "SYNCH_S3_SECRET_KEY=secret",
          "SYNCH_S3_READ_BUCKET=cinet",
          `SYNCH_S3_WRITE_BUCKET=${name.replace(" ", "-")}`,
        ].join("\n"),
      );
      return { name, shared };
    });
    const job = async (
      host,
      step,
      families = "go",
      jobWorkspace = workspace,
    ) => {
      const temp = join(root, host.name, "temp");
      mkdirSync(temp, { recursive: true });
      mkdirSync(join(root, host.name, "home"), { recursive: true });
      writeFileSync(join(temp, "env"), "");
      const env = {
        ...process.env,
        // These hosts publish and restore snapshots: trusted runs, whatever
        // event the CI job itself runs under, on slots they name themselves
        // as privileged workflows do.
        GITHUB_EVENT_NAME: "push",
        SYNCH_CACHE_SLOT: `${host.name} 1`,
        // A fresh home: the selector links caches under $HOME.
        HOME: join(root, host.name, "home"),
        RUNNER_OS: "macOS",
        RUNNER_NAME: `${host.name} 1`,
        RUNNER_TEMP: temp,
        RUNNER_TOOL_CACHE: join(root, host.name, "_tool"),
        GITHUB_ENV: join(temp, "env"),
        GITHUB_WORKSPACE: jobWorkspace,
        SYNCH_CACHE_SHARED_DIRECTORY: host.shared,
        INPUT_FAMILIES: families,
        "INPUT_GO-VERSION-FILE": "go/go.mod",
      };
      const { stdout } = await run("node", [join(action, `${step}.mjs`)], {
        env,
      });
      return stdout;
    };
    const goCache = (host) =>
      join(
        host.shared,
        "comma-toolchains",
        Buffer.from(`${host.name} 1`).toString("hex"),
        "tools",
        "go",
      );

    // The first host misses everywhere, installs, and publishes its toolchain.
    assert.match(await job(hosts[0], "main"), /no peer snapshot for 1\.25\.3/);
    // A real install comes seconds after the stamp; Linux file times are
    // coarse enough that a directory made at once can share its timestamp.
    const stamp = join(root, hosts[0].name, "temp", "synch-cache.stamp");
    const past = new Date(statSync(stamp).mtimeMs - 5000);
    utimesSync(stamp, past, past);
    mkdirSync(join(goCache(hosts[0]), "1.25.3", "arm64"), { recursive: true });
    writeFileSync(join(goCache(hosts[0]), "1.25.3", "arm64.complete"), "");
    assert.match(await job(hosts[0], "post"), /published 1\.25\.3/);
    assert.equal(puts.length, 1);

    // A peer restores that snapshot instead of downloading Go again.
    assert.match(await job(hosts[1], "main"), /restored 1\.25\.3 from peers/);
    assert.ok(existsSync(join(goCache(hosts[1]), "1.25.3", "arm64.complete")));
    assert.doesNotMatch(await job(hosts[1], "post"), /published/);

    // Once satisfied, later jobs neither download nor publish this key.
    assert.doesNotMatch(await job(hosts[1], "main"), /Synch cache/);
    assert.doesNotMatch(await job(hosts[0], "main"), /Synch cache/);
    assert.doesNotMatch(await job(hosts[0], "post"), /Synch cache/);
    assert.equal(puts.length, 1);

    // The pnpm store is content-addressed: a peer snapshot fills an empty
    // store, and a store that already holds packages is left to pnpm.
    const store = (host) =>
      join(
        host.shared,
        "comma-toolchains",
        Buffer.from(`${host.name} 1`).toString("hex"),
        "pnpm-store",
      );
    mkdirSync(store(hosts[0]), { recursive: true });
    writeFileSync(join(store(hosts[0]), "package-a"), "a");
    assert.match(
      await job(hosts[0], "main", "pnpm-store"),
      /pnpm-store: local store already populated/,
    );
    const pnpmStamp = join(root, hosts[0].name, "temp", "synch-cache.stamp");
    utimesSync(pnpmStamp, past, past);
    writeFileSync(join(store(hosts[0]), "package-b"), "b");
    assert.match(
      await job(hosts[0], "post", "pnpm-store"),
      /pnpm-store: published/,
    );
    mkdirSync(store(hosts[1]), { recursive: true });
    writeFileSync(join(store(hosts[1]), "package-a"), "a");
    assert.match(
      await job(hosts[1], "main", "pnpm-store"),
      /pnpm-store: local store already populated/,
    );
    assert.equal(existsSync(join(store(hosts[1]), "package-b")), false);
    assert.match(
      await job(hosts[2], "main", "pnpm-store"),
      /pnpm-store: restored .* from peers/,
    );
    assert.equal(readFileSync(join(store(hosts[2]), "package-b"), "utf8"), "b");

    // TLC gets the same directory through GITHUB_ENV and the peer transport.
    await job(hosts[0], "main", "tla");
    const tlaCache = (host) => {
      const output = readFileSync(join(root, host.name, "temp", "env"), "utf8");
      return output.match(/^TLA_CACHE_DIR=(.+)$/m)[1];
    };
    const firstTlaCache = tlaCache(hosts[0]);
    const jar = "tla2tools-1.7.4.jar";
    utimesSync(stamp, past, past);
    writeFileSync(join(firstTlaCache, jar), "TLC download fixture");
    assert.match(await job(hosts[0], "post", "tla"), /tla: published/);
    assert.match(
      await job(hosts[1], "main", "tla"),
      /tla: restored .* from peers/,
    );
    assert.equal(
      readFileSync(join(tlaCache(hosts[1]), jar), "utf8"),
      "TLC download fixture",
    );
    assert.notEqual(firstTlaCache, tlaCache(hosts[1]));
    assert.doesNotMatch(await job(hosts[1], "main", "tla"), /tla: restored/);
    assert.equal(
      readFileSync(join(tlaCache(hosts[1]), jar), "utf8"),
      "TLC download fixture",
    );

    // setup-java discovers Temurin by its tool-cache directory and completion
    // marker. Restore both on another host, then after guest replacement.
    const javaCache = (host) =>
      join(root, host.name, "_tool", "Java_Temurin-Hotspot_jdk");
    await job(hosts[0], "main", "java");
    utimesSync(stamp, past, past);
    const javaHome = "21.0.8-9/arm64/Contents/Home";
    mkdirSync(join(javaCache(hosts[0]), javaHome, "bin"), { recursive: true });
    writeFileSync(
      join(javaCache(hosts[0]), javaHome, "bin", "java"),
      '#!/bin/sh\nprintf "Temurin fixture\\n"\n',
      { mode: 0o755 },
    );
    writeFileSync(join(javaCache(hosts[0]), "21.0.8-9", "arm64.complete"), "");
    assert.match(await job(hosts[0], "post", "java"), /java: published 21/);
    for (let guest = 0; guest < 2; guest++) {
      assert.match(
        await job(hosts[1], "main", "java"),
        /java: restored 21 from peers/,
      );
      assert.ok(
        existsSync(join(javaCache(hosts[1]), "21.0.8-9", "arm64.complete")),
      );
      assert.equal(
        execFileSync(join(javaCache(hosts[1]), javaHome, "bin", "java"), {
          encoding: "utf8",
        }),
        "Temurin fixture\n",
      );
      rmSync(javaCache(hosts[1]), { recursive: true });
    }

    // Rust builds retain dependency downloads, compiled crates, and keyed
    // native binaries when the next job lands on another host.
    // A stand-in for rustup: installing writes a toolchain that runs and has
    // every requested target's standard library, and counts the downloads.
    const rustupBin = join(root, "rustup-bin");
    const downloads = join(root, "rustup-downloads");
    mkdirSync(rustupBin, { recursive: true });
    writeFileSync(
      join(rustupBin, "rustup"),
      [
        "#!/usr/bin/env bash",
        "set -euo pipefail",
        `echo "$*" >> ${JSON.stringify(downloads)}`,
        'dir="$RUSTUP_HOME/toolchains/$3-aarch64-apple-darwin"',
        'mkdir -p "$dir/bin"',
        "printf '#!/bin/sh\\necho rustc fixture\\n' > \"$dir/bin/rustc\"",
        'chmod +x "$dir/bin/rustc"',
        'targets="${*##*--target }"',
        'for t in ${targets//,/ }; do mkdir -p "$dir/lib/rustlib/$t/lib"; done',
      ].join("\n") + "\n",
    );
    chmodSync(join(rustupBin, "rustup"), 0o755);
    const script = "systems/station/scripts/native.ts";
    mkdirSync(join(workspace, "systems/station/scripts"), { recursive: true });
    writeFileSync(join(workspace, script), readFileSync(join(repository, script)));
    const crate = join(workspace, "systems/station/vendor/noq-udp");
    mkdirSync(join(crate, "src"), { recursive: true });
    writeFileSync(join(crate, "Cargo.toml"), "[package]");
    const rustSource = join(crate, "src/lib.rs");
    writeFileSync(rustSource, "a");
    // Keys as the workflows make them: the job's kind, its inputs' hash, the SDK.
    const stationKey = (hash) => `station-rust-v1-${hash.repeat(64)}-26.2`;
    const rust = async (host, mode, key = stationKey("a")) => {
      const temp = join(root, host.name, "rust-job");
      mkdirSync(temp, { recursive: true });
      const output = join(temp, "env");
      writeFileSync(output, "");
      const { stdout } = await run(
        "bash",
        [join(action, "station-rust-cache.sh"), mode],
        {
          env: {
            ...process.env,
            // This job publishes its toolchain: a trusted run.
            GITHUB_EVENT_NAME: "push",
            RUNNER_OS: "macOS",
            HOME: temp,
            PATH: `${rustupBin}:${process.env.PATH}`,
            RUNNER_TEMP: temp,
            GITHUB_ENV: output,
            SYNCH_CACHE_SHARED_DIRECTORY: host.shared,
            GITHUB_WORKSPACE: workspace,
            RUST_CACHE_KEY: key,
          },
        },
      );
      const values = Object.fromEntries(
        readFileSync(output, "utf8")
          .trim()
          .split("\n")
          .filter(Boolean)
          .map((line) => {
            const at = line.indexOf("=");
            return [line.slice(0, at), line.slice(at + 1)];
          }),
      );
      return { values, stdout };
    };
    const { values: rustA } = await rust(hosts[0], "restore");
    const modified = (file) => statSync(file, { bigint: true }).mtimeNs;
    const builtFrom = modified(rustSource);
    assert.notEqual(builtFrom, modified(join(crate, "Cargo.toml")));
    const depInfo = "release/examples/mesh_station.d";
    const crossDepInfo = "aarch64-apple-ios/debug/examples/relay.d";
    const rustEntries = [
      ["CARGO_TARGET_DIR", crossDepInfo, "relay: src/b.rs"],
      ["CARGO_TARGET_DIR", depInfo, "mesh_station: src/a.rs"],
      ["CARGO_HOME", "registry/crate", "download"],
      ["CARGO_HOME", "git/checkout", "git dependency"],
      ["CARGO_TARGET_DIR", "native/mesh/dependency.rlib", "compiled crate"],
      ["COMMA_STATION_NATIVE_CACHE", "mesh/source-key/mesh.node", "native binary"],
    ];
    for (const [variable, path, content] of rustEntries) {
      const file = join(rustA[variable], path);
      mkdirSync(join(file, ".."), { recursive: true });
      writeFileSync(file, content);
    }
    writeFileSync(
      join(rustA.CARGO_HOME, "credentials.toml"),
      "private fixture",
    );
    await rust(hosts[0], "save");
    utimesSync(rustSource, 2000000000, 2000000000);
    const { values: rustB, stdout: rustRestore } = await rust(
      hosts[1],
      "restore",
    );
    assert.match(rustRestore, /station-rust: restored/);
    for (const [variable, path, content] of rustEntries) {
      assert.equal(readFileSync(join(rustB[variable], path), "utf8"), content);
    }
    assert.equal(existsSync(join(rustB.CARGO_HOME, "credentials.toml")), false);
    assert.equal(modified(rustSource), builtFrom);
    const uploads = () => puts.filter((name) => name.includes("/station-rust/")).length;
    const beforeSave = uploads();
    // Cargo rewrites the example dependency list on a fresh test run.
    const dependencies = join(rustB.CARGO_TARGET_DIR, depInfo);
    writeFileSync(dependencies, "mesh_station: src/a.rs");
    utimesSync(join(rustB.CARGO_TARGET_DIR, crossDepInfo), 1, 1);
    utimesSync(dependencies, 1, 1);
    await rust(hosts[1], "save");
    assert.equal(uploads(), beforeSave);
    writeFileSync(dependencies, "mesh_station: src/b.rs");
    utimesSync(dependencies, 1, 1);
    await rust(hosts[1], "save");
    assert.equal(uploads(), beforeSave + 1);
    writeFileSync(dependencies, "mesh_station: src/a.rs");
    writeFileSync(join(rustB.CARGO_TARGET_DIR, "new.rlib"), "new");
    await rust(hosts[1], "save");
    assert.equal(uploads(), beforeSave + 2);
    await rust(hosts[1], "restore");
    writeFileSync(join(rustB.COMMA_STATION_NATIVE_CACHE, "new.node"), "new");
    await rust(hosts[1], "save");
    assert.equal(uploads(), beforeSave + 3);
    // A key nothing was published under (a changed lockfile) starts from the
    // newest snapshot of the same kind of job: Cargo rebuilds only what
    // changed. Another kind's, published after it, is not taken.
    await rust(hosts[0], "save", `phone-mesh-rust-v1-client-mesh-ios-arm64-${"c".repeat(64)}-26.2`);
    writeFileSync(rustSource, "b");
    utimesSync(rustSource, 1, 1);
    const { values: rustC, stdout: rustFallback } = await rust(
      hosts[2],
      "restore",
      stationKey("b"),
    );
    assert.match(rustFallback, new RegExp(`station-rust: restored ${stationKey("a")} from peers`));
    for (const [variable, path, content] of rustEntries) {
      assert.equal(readFileSync(join(rustC[variable], path), "utf8"), content);
    }
    assert.equal(existsSync(join(rustC.CARGO_HOME, "credentials.toml")), false);
    const outputTime = modified(join(rustC.CARGO_TARGET_DIR, "new.rlib"));
    assert.ok(modified(rustSource) > outputTime);
    const beforeFallback = uploads();
    await rust(hosts[2], "save", stationKey("b"));
    assert.equal(uploads(), beforeFallback + 1);
    // The toolchain a job installed reaches another host's guest once, in a
    // snapshot of its own (one per version, not one per Rust key), with every
    // target the clients' mesh builds.
    assert.equal(readFileSync(downloads, "utf8").trim().split("\n").length, 1);
    assert.match(rustRestore, /rust-toolchain: restored rust-[^ ]*-clients-/);
    for (const values of [rustB, rustC]) {
      const toolchains = readdirSync(join(values.RUSTUP_HOME, "toolchains"));
      assert.equal(toolchains.length, 1);
      for (const target of ["aarch64-linux-android", "aarch64-apple-ios", "aarch64-apple-ios-sim", "wasm32-unknown-unknown"]) {
        assert.ok(existsSync(join(values.RUSTUP_HOME, "toolchains", toolchains[0], "lib/rustlib", target, "lib")));
      }
    }
    // The installing host keeps a copy, used when no peer can serve one.
    for (const key of objects.keys()) {
      if (key.includes("/rust-toolchain/")) objects.delete(key);
    }
    const { stdout: fromHost } = await rust(hosts[0], "restore");
    assert.match(fromHost, /Rust toolchain: restored rust-[^ ]*-clients-[^ ]* from this host/);
    assert.equal(readFileSync(downloads, "utf8").trim().split("\n").length, 1);

    // A complete dependency archive transfers once and retains relative links.
    // A second producer cannot overwrite the immutable install for that key.
    const snapshot = async (host, mode, archive, policy = "immutable") =>
      run(
        "bash",
        [
          join(action, "synch-snapshot.sh"),
          mode,
          "node-modules",
          "fixture",
          archive,
          policy,
        ],
        {
          env: {
            ...process.env,
            // Saves publish: trusted runs, whatever event the CI job runs
            // under.
            GITHUB_EVENT_NAME: "push",
            RUNNER_OS: "macOS",
            SYNCH_CACHE_SHARED_DIRECTORY: host.shared,
            SYNCH_S3_LOCK_BUCKET: "lock",
          },
        },
      );
    const source = join(root, "dependency-source");
    mkdirSync(join(source, "node_modules/dep"), { recursive: true });
    writeFileSync(join(source, "node_modules/dep/index.js"), "dependency");
    execFileSync("ln", ["-s", "dep", join(source, "node_modules/alias")]);
    const archiveA = join(root, "install-a.tar");
    const archiveB = join(root, "install-b.tar");
    execFileSync("tar", ["-cf", archiveA, "-C", source, "."]);
    await snapshot(hosts[0], "save", archiveA);
    assert.deepEqual(requests, ["HEAD", "lock PUT", "HEAD", "PUT", "lock DELETE"]);
    await snapshot(hosts[1], "restore", archiveB);
    const restored = join(root, "dependency-restored");
    mkdirSync(restored);
    execFileSync("tar", ["-xf", archiveB, "-C", restored]);
    assert.equal(
      readFileSync(join(restored, "node_modules/alias/index.js"), "utf8"),
      "dependency",
    );
    const uploaded = puts.length;
    requests.length = 0;
    await snapshot(hosts[1], "save", archiveB);
    assert.equal(puts.length, uploaded);
    assert.deepEqual(requests, ["HEAD"]);
    requests.length = 0;
    await snapshot(hosts[1], "save", archiveB, "mutable");
    assert.deepEqual(requests, ["lock PUT", "PUT", "lock DELETE"]);
    rmSync(archiveB);
    const object = [...objects.keys()].find((key) =>
      key.endsWith("/node-modules/fixture.tar"),
    );
    const peer = objects.get(object);
    objects.delete(object);
    peerDuringLock = () => objects.set(object, peer);
    requests.length = 0;
    await snapshot(hosts[0], "save", archiveA);
    assert.deepEqual(requests, ["HEAD", "lock PUT", "HEAD", "lock DELETE"]);
    objects.set(object, {
      body: Buffer.from("truncated archive"),
      at: new Date(s3BaseMs + (puts.length + 1) * 1000).toISOString(),
    });
    await snapshot(hosts[1], "restore", archiveB);
    assert.equal(existsSync(archiveB), false);
    // Missing gateway configuration leaves a cold install to the caller.
    await snapshot({ shared: join(root, "no-gateway") }, "restore", archiveB);
    assert.equal(existsSync(archiveB), false);
  } finally {
    server.close();
    rmSync(root, { recursive: true, force: true });
  }
});
