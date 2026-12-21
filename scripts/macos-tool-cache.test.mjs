import { test } from "node:test";
import assert from "node:assert/strict";
import {
  statSync,
  renameSync,
  symlinkSync,
  mkdtempSync,
  mkdirSync,
  writeFileSync,
  readFileSync,
  rmSync,
  existsSync,
  realpathSync,
  readdirSync,
  utimesSync,
  chmodSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { execFileSync, spawn } from "node:child_process";

const selector = fileURLToPath(
  new URL(
    "../.github/actions/setup-macos-cache/select-cache.sh",
    import.meta.url,
  ),
);

test("runner-native Go paths and Playwright downloads survive guest replacement", () => {
  const root = mkdtempSync(join(tmpdir(), "comma tools-"));
  try {
    const shared = join(root, "My Shared Files", "cache");
    mkdirSync(shared, { recursive: true });
    const select = (
      guest,
      slot = "tokyo / 1",
      os = "macOS",
      mount = shared,
      extra = {},
    ) => {
      const tools = join(root, guest, "_tool");
      // Each guest is a fresh VM with its own home.
      const home = join(root, guest, "home");
      mkdirSync(home, { recursive: true });
      const env = join(root, `${guest}.env`);
      writeFileSync(env, "");
      execFileSync("bash", [selector, mount], {
        env: {
          ...process.env,
          // An untrusted guest selects: no ambient event decides the slot.
          GITHUB_EVENT_NAME: "pull_request",
          HOME: home,
          RUNNER_OS: os,
          RUNNER_NAME: slot,
          RUNNER_TOOL_CACHE: tools,
          GITHUB_ENV: env,
          GITHUB_OUTPUT: join(root, `${guest}.output`),
          ...extra,
        },
      });
      const values = Object.fromEntries(
        readFileSync(env, "utf8")
          .trim()
          .split("\n")
          .filter(Boolean)
          .map((line) => {
            const index = line.indexOf("=");
            return [line.slice(0, index), line.slice(index + 1)];
          }),
      );
      return {
        tools,
        browsers: values.PLAYWRIGHT_BROWSERS_PATH,
        // The store path is the same on every runner; where it leads is the slot's.
        pnpmStore:
          values.npm_config_store_dir &&
          realpathSync(values.npm_config_store_dir),
      };
    };
    // Image tools must survive migration; unrelated tool families remain local.
    const original = join(root, "guest1", "_tool");
    mkdirSync(join(original, "go", "1.26.6", "arm64"), { recursive: true });
    writeFileSync(join(original, "go", "1.26.6", "arm64.complete"), "");
    writeFileSync(
      join(original, "go", "1.26.6", "arm64", "installed"),
      "image Go",
    );
    mkdirSync(join(original, "node"));
    writeFileSync(join(original, "node", "installed"), "image Node");
    const first = select("guest1");
    assert.equal(
      readFileSync(join(first.tools, "node", "installed"), "utf8"),
      "image Node",
    );
    assert.ok(
      realpathSync(join(first.tools, "go")).startsWith(realpathSync(shared)),
      "setup-go must reach shared storage through the runner-provided root",
    );
    const backup = readdirSync(first.tools).find((name) =>
      name.startsWith("comma-go-backup."),
    );
    assert.equal(
      readFileSync(
        join(first.tools, backup, "go", "1.26.6", "arm64", "installed"),
        "utf8",
      ),
      "image Go",
    );
    writeFileSync(join(first.browsers, "chromium-fixture"), "browser download");
    // setup-go's actual tool-cache root is supplied by the runner, not an output.
    mkdirSync(join(first.tools, "go", "1.27.0", "arm64"), { recursive: true });
    writeFileSync(join(first.tools, "go", "1.27.0", "arm64.complete"), "");
    const second = select("guest2");
    assert.ok(existsSync(join(second.tools, "go", "1.27.0", "arm64.complete")));
    assert.equal(
      readFileSync(
        join(second.tools, "go", "1.26.6", "arm64", "installed"),
        "utf8",
      ),
      "image Go",
    );
    assert.equal(
      readFileSync(join(second.browsers, "chromium-fixture"), "utf8"),
      "browser download",
    );
    assert.equal(
      realpathSync(join(second.tools, "go")),
      realpathSync(join(first.tools, "go")),
    );
    assert.ok(existsSync(first.pnpmStore));
    assert.equal(second.pnpmStore, first.pnpmStore);
    assert.deepEqual(select("guest2"), second); // repeated setup is safe
    const other = select("guest3", "tokyo / 2");
    assert.equal(
      existsSync(join(other.tools, "go", "1.27.0", "arm64.complete")),
      false,
    );
    assert.equal(existsSync(join(other.browsers, "chromium-fixture")), false);
    assert.notEqual(other.pnpmStore, first.pnpmStore);
    const linux = select("linux", "tokyo", "Linux");
    assert.equal(existsSync(linux.tools), false);
    assert.equal(linux.browsers, undefined);
    assert.equal(linux.pnpmStore, undefined);
    // ARC pods on one node share the slot their runner image names, whatever
    // their single-use runner names.
    const pod = (guest, name) =>
      select(guest, name, "Linux", shared, { SYNCH_CACHE_SLOT: "ci-linux09" });
    const pod1 = pod("pod1", "pvg-linux-arm64-a");
    writeFileSync(join(pod1.browsers, "chromium-linux"), "browser download");
    const pod2 = pod("pod2", "pvg-linux-arm64-b");
    assert.equal(pod2.pnpmStore, pod1.pnpmStore);
    assert.equal(
      readFileSync(join(pod2.browsers, "chromium-linux"), "utf8"),
      "browser download",
    );
    assert.notEqual(pod1.pnpmStore, first.pnpmStore);
    const absent = select(
      "absent",
      "tokyo",
      "macOS",
      join(root, "absent-mount"),
    );
    assert.equal(existsSync(absent.tools), false);
    assert.equal(absent.browsers, undefined);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a trusted run keeps its own slot apart from pull_request guests", () => {
  const root = mkdtempSync(join(tmpdir(), "comma slot-"));
  try {
    const shared = join(root, "My Shared Files", "cache");
    mkdirSync(shared, { recursive: true });
    const select = (guest, event) => {
      const tools = join(root, guest, "_tool");
      const home = join(root, guest, "home");
      mkdirSync(home, { recursive: true });
      const env = join(root, `${guest}.env`);
      writeFileSync(env, "");
      execFileSync("bash", [selector, shared], {
        env: {
          ...process.env,
          HOME: home,
          RUNNER_OS: "macOS",
          RUNNER_NAME: "tokyo 1",
          RUNNER_TOOL_CACHE: tools,
          GITHUB_ENV: env,
          GITHUB_OUTPUT: join(root, `${guest}.output`),
          // The empty event stands for unset: an ambient pull_request (the
          // CI job's own event) never decides the slot for a local script.
          GITHUB_EVENT_NAME: event || "",
        },
      });
      const values = Object.fromEntries(
        readFileSync(env, "utf8")
          .trim()
          .split("\n")
          .filter(Boolean)
          .map((line) => {
            const index = line.indexOf("=");
            return [line.slice(0, index), line.slice(index + 1)];
          }),
      );
      const store = realpathSync(values.npm_config_store_dir);
      assert.equal(
        realpathSync(values.COREPACK_HOME),
        join(store, "..", "corepack"),
      );
      return store;
    };
    // The untrusted pull_request guests of one host share the plain slot;
    // a trusted run restores nothing they wrote there.
    const untrusted = select("guest-pr", "pull_request");
    assert.equal(select("guest-pr2", "pull_request_target"), untrusted);
    // A run with no event (a test, a local script) keeps the plain slot too.
    assert.equal(select("guest-none", ""), untrusted);
    const trusted = select("guest-push", "push");
    assert.notEqual(trusted, untrusted);
    assert.ok(trusted.startsWith(realpathSync(shared)));
    assert.ok(
      Buffer.from("tokyo 1-trusted").toString("hex").length > 0 &&
        trusted.includes(Buffer.from("tokyo 1-trusted").toString("hex")),
      "the trusted slot names the run's trust",
    );
    // An explicit slot (a signing job) is its own, whatever the event.
    mkdirSync(join(root, "guest-sign", "home"), { recursive: true });
    execFileSync("bash", [selector, shared], {
      env: {
        ...process.env,
        HOME: join(root, "guest-sign", "home"),
        RUNNER_OS: "macOS",
        RUNNER_NAME: "tokyo 1",
        SYNCH_CACHE_SLOT: "tokyo 1-signing",
        RUNNER_TOOL_CACHE: join(root, "guest-sign", "_tool"),
        GITHUB_ENV: join(root, "guest-sign.env"),
        GITHUB_OUTPUT: join(root, "guest-sign.output"),
      },
    });
    const signingEnv = readFileSync(join(root, "guest-sign.env"), "utf8");
    assert.ok(
      signingEnv.includes(Buffer.from("tokyo 1-signing").toString("hex")),
      "an explicit slot wins over the derived one",
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a fresh guest copies only the image Go versions shared storage lacks", () => {
  const root = mkdtempSync(join(tmpdir(), "comma go-"));
  try {
    const shared = join(root, "cache");
    mkdirSync(shared, { recursive: true });
    const guest = (name, versions) => {
      const tools = join(root, name, "_tool");
      for (const [version, content, complete] of versions) {
        mkdirSync(join(tools, "go", version, "arm64"), { recursive: true });
        writeFileSync(
          join(tools, "go", version, "arm64", "installed"),
          content,
        );
        if (complete) {
          writeFileSync(join(tools, "go", version, "arm64.complete"), "");
        }
      }
      const env = join(root, `${name}.env`);
      writeFileSync(env, "");
      mkdirSync(join(root, name, "home"), { recursive: true });
      execFileSync("bash", [selector, shared], {
        env: {
          ...process.env,
          // A fresh guest selects: no ambient event decides the slot.
          GITHUB_EVENT_NAME: "pull_request",
          // A fresh home: the selector links caches under $HOME.
          HOME: join(root, name, "home"),
          RUNNER_OS: "macOS",
          RUNNER_NAME: "pvg 1",
          RUNNER_TOOL_CACHE: tools,
          GITHUB_ENV: env,
        },
      });
      return (version) =>
        readFileSync(join(tools, "go", version, "arm64", "installed"), "utf8");
    };
    guest("guest1", [
      ["1.26.6", "first image", true],
      ["1.25.3", "unfinished", false],
    ]);
    // The next guest's image carries the same versions. One shared storage
    // already holds whole is left alone; one without its completion marker
    // there is copied again.
    const second = guest("guest2", [
      ["1.26.6", "second image", true],
      ["1.25.3", "second image", true],
    ]);
    assert.equal(second("1.26.6"), "first image");
    assert.equal(second("1.25.3"), "second image");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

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
    const past = new Date(Date.now() - 5000);
    const stamp = join(root, hosts[0].name, "temp", "synch-cache.stamp");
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

const installer = fileURLToPath(
  new URL(
    "../.github/actions/setup-macos-cache/install-node-modules.sh",
    import.meta.url,
  ),
);

test("Mac PRs can read main installs across host slots without publishing or pruning", (t) => {
  const root = mkdtempSync(join(tmpdir(), "comma slots-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const shared = join(root, "shared cache");
  mkdirSync(shared);
  writeFileSync(
    join(root, "pnpm"),
    `#!/bin/sh
set -eu
if [ "$1" = install ]; then
  if [ -f node_modules/source ]; then cat node_modules/source; else echo cold; fi
  mkdir -p node_modules
  echo "\${COMMA_NODE_MODULES_SCOPE:-full}" > node_modules/source
else
  printf 'prepare '
  cat node_modules/source
fi >> calls
`,
    { mode: 0o755 },
  );
  const guest = (runner, event, slot = "") => {
    const home = mkdtempSync(join(root, "home-"));
    const env = {
      ...process.env,
      PATH: `${root}:${process.env.PATH}`,
      HOME: home,
      GITHUB_ENV: join(home, "env"),
      GITHUB_EVENT_NAME: event,
      GITHUB_REF: "refs/heads/main",
      RUNNER_NAME: runner,
      RUNNER_OS: "macOS",
      RUNNER_TOOL_CACHE: join(home, "tools"),
      SYNCH_CACHE_SHARED_DIRECTORY: shared,
      SYNCH_CACHE_SLOT: slot,
      COMMA_ELECTRON_PREFETCH: "0",
      COMMA_NODE_MODULES_SNAPSHOTS: "1",
    };
    writeFileSync(env.GITHUB_ENV, "");
    execFileSync("bash", [selector, shared], { env });
    const cache = readFileSync(env.GITHUB_ENV, "utf8").match(/^COMMA_NODE_MODULES_CACHE=(.+)$/m)?.[1];
    const run = (scope, lock = "a", override = cache) => {
      const repo = mkdtempSync(join(root, "guest-"));
      execFileSync("git", ["init", "-q", repo]);
      writeFileSync(join(repo, "pnpm-lock.yaml"), lock);
      execFileSync("bash", [installer], {
        cwd: repo,
        env: { ...env, COMMA_NODE_MODULES_CACHE: override, COMMA_NODE_MODULES_SCOPE: scope },
      });
      return readFileSync(join(repo, "calls"), "utf8").trim();
    };
    return { cache, run };
  };
  const main = guest("tokyo 1", "push");
  const pr = guest("tokyo 1", "pull_request");
  const peer = guest("tokyo 2", "pull_request_target");
  assert.equal(main.run("e2e"), "cold");
  assert.equal(main.run("core"), "cold\nprepare core");
  assert.equal(main.run(""), "cold");
  const stale = join(main.cache, "stale.tar");
  writeFileSync(stale, "");
  const state = () => readdirSync(main.cache, { recursive: true }).sort().map((path) => {
    const { mtimeMs, size } = statSync(join(main.cache, path));
    return [path, mtimeMs, size];
  });
  for (const [path] of state()) utimesSync(join(main.cache, path), 1, 1);
  const before = state();
  assert.equal(pr.run(""), "prepare full");
  assert.equal(peer.run("e2e"), "prepare e2e");
  assert.equal(peer.run("core"), "prepare core");
  assert.equal(peer.run("core", "b"), "core\nprepare core");
  assert.equal(peer.run("e2e", "b"), "full");
  assert.equal(peer.run("", "b"), "full");
  assert.equal(pr.run("", "b", main.cache), "cold");
  assert.equal(guest("tokyo 2", "pull_request", "tokyo 1-trusted").cache, undefined);
  assert.equal(guest("tokyo 2", "workflow_dispatch").run(""), "cold");
  assert.equal(guest("tokyo 2", "pull_request", "isolated").run(""), "cold");
  assert.equal(guest("other 1", "pull_request").run(""), "cold");
  assert.deepEqual(state(), before);

  // A missing filtered tree falls back to the exact full tree. Links in
  // the borrowed slot must not redirect a lookup into another directory.
  rmSync(join(main.cache, "e2e"), { recursive: true });
  assert.equal(peer.run("e2e"), "prepare full");
  const full = join(main.cache, "main");
  const archive = join(full, readdirSync(full)[0]);
  const saved = join(root, "copy.tar");
  renameSync(archive, saved);
  symlinkSync(saved, archive);
  assert.equal(peer.run(""), "cold");
  rmSync(archive);
  renameSync(saved, archive);
  renameSync(full, join(pr.cache, "main"));
  symlinkSync(join(pr.cache, "main"), full);
  assert.equal(peer.run(""), "cold");

  // A valid archive in the plain slot must not satisfy a trusted guest.
  rmSync(full);
  for (const event of ["workflow_dispatch", "push"]) {
    const trusted = guest("tokyo 1", event);
    assert.equal(trusted.run("", "a", pr.cache), "cold");
    assert.equal(trusted.run(""), "cold");
  }
});

test("a guest restores main's install and installs only what its lockfile changes", () => {
  const root = mkdtempSync(join(tmpdir(), "comma modules-"));
  try {
    const cache = join(root, "shared", "comma-node-modules");
    // pnpm stand-in: an install records "installed", or "updated" over a tree
    // restored from another lockfile; a restored tree of the same lockfile
    // only runs prepare, which records whether the dependencies were there.
    const bin = join(root, "bin");
    mkdirSync(bin);
    writeFileSync(
      join(bin, "pnpm"),
      [
        "#!/usr/bin/env bash",
        'if [[ "$1" == run ]]; then',
        '  if [[ -f node_modules/dep/index.js ]]; then echo reused >> "$INSTALL_LOG"; else echo missing >> "$INSTALL_LOG"; fi',
        "  exit 0",
        "fi",
        'if [[ -f node_modules/dep/index.js ]]; then echo updated >> "$INSTALL_LOG"; else echo installed >> "$INSTALL_LOG"; fi',
        "mkdir -p node_modules/dep packages/app/node_modules",
        "echo dependency > node_modules/dep/index.js",
        "ln -sfn ../../../node_modules/dep packages/app/node_modules/dep",
        "",
      ].join("\n"),
      { mode: 0o755 },
    );
    const install = (guest, lockfile, extraEnv = {}) => {
      const repo = join(root, guest);
      mkdirSync(join(repo, "clients"), { recursive: true });
      writeFileSync(join(repo, "pnpm-lock.yaml"), lockfile);
      execFileSync("git", ["init", "-q", repo]);
      const log = join(root, `${guest}.log`);
      execFileSync("bash", [installer], {
        cwd: repo,
        env: {
          ...process.env,
          PATH: `${bin}:${process.env.PATH}`,
          COMMA_NODE_MODULES_CACHE: cache,
          RUNNER_OS: "macOS",
          SYNCH_CACHE_SHARED_DIRECTORY: join(root, "isolated shared"),
          INSTALL_LOG: log,
          ...extraEnv,
        },
      });
      return { repo, result: readFileSync(log, "utf8").trim() };
    };
    const main = { GITHUB_EVENT_NAME: "push", GITHUB_REF: "refs/heads/main" };
    const branch = {
      GITHUB_EVENT_NAME: "pull_request",
      GITHUB_REF: "refs/pull/1/merge",
    };
    const snapshots = () =>
      readdirSync(join(cache, "main")).filter((name) => name.endsWith(".tar"));
    // Only main keeps its install.
    assert.equal(install("guest1", "lock: 1", main).result, "installed");
    assert.equal(snapshots().length, 1);
    const archive = join(cache, "main", snapshots()[0]);
    const legacy = join(root, "legacy");
    mkdirSync(legacy);
    execFileSync("tar", ["-xf", archive, "-C", legacy]);
    assert.equal(readFileSync(join(legacy, "node_modules/dep/index.js"), "utf8"), "dependency\n");
    execFileSync("tar", ["-cf", archive, "-C", legacy, "node_modules", "packages"]);
    const second = install("guest2", "lock: 1", branch);
    assert.equal(second.result, "reused");
    assert.equal(
      readFileSync(
        join(second.repo, "packages", "app", "node_modules", "dep", "index.js"),
        "utf8",
      ).trim(),
      "dependency",
    );
    // A branch on another lockfile starts from main's install and keeps none.
    assert.equal(install("guest3", "lock: 2", branch).result, "updated");
    assert.equal(snapshots().length, 1);
    // Main keeps its two newest installs.
    const [lock1] = snapshots();
    assert.equal(install("guest4", "lock: 2", main).result, "updated");
    assert.equal(snapshots().length, 2);
    const hourAgo = new Date(Date.now() - 3_600_000);
    utimesSync(join(cache, "main", lock1), hourAgo, hourAgo);
    assert.equal(install("guest5", "lock: 3", main).result, "updated");
    assert.deepEqual(snapshots().includes(lock1), false);
    assert.equal(snapshots().length, 2);
    // Archives of the earlier layout stay while a branch on the earlier
    // script still touches them, and go after three unused days.
    const fresh = join(cache, "fresh.tar");
    const stale = join(cache, "stale.tar");
    writeFileSync(fresh, "");
    writeFileSync(stale, "");
    const longAgo = new Date("2020-01-01T00:00:00Z");
    utimesSync(stale, longAgo, longAgo);
    install("guest6", "lock: 3", branch);
    assert.equal(existsSync(fresh), true);
    assert.equal(existsSync(stale), false);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Computer Use installs the E2E dependencies for its permission probes", (t) => {
  const root = mkdtempSync(join(tmpdir(), "computer-use-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const workflow = fileURLToPath(
    new URL("../.github/workflows/client-checks.yml", import.meta.url),
  );
  const step = execFileSync("ruby", [
    "-ryaml",
    "-e",
    `steps = YAML.safe_load(File.read(ARGV.first), aliases: true).fetch("jobs").fetch("computer-use").fetch("steps")
     print steps.find { |s| s["id"] == "native-checks" }.fetch("run")`,
    workflow,
  ]);
  const stub = (path, body = "exit 0") => {
    mkdirSync(join(root, path, ".."), { recursive: true });
    writeFileSync(join(root, path), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
  };
  stub("swift");
  stub("python3");
  stub(".github/actions/host-snapshot/computer-use.sh");
  stub("systems/station/computer-use/scripts/package-computer-use-helper.sh");
  stub(
    ".github/actions/setup-macos-cache/install-node-modules.sh",
    'echo "$COMMA_NODE_MODULES_SCOPE $*" > "$RUNNER_TEMP/install"',
  );
  mkdirSync(join(root, "clients"));
  execFileSync("bash", ["-e", "-o", "pipefail"], {
    cwd: join(root, "clients"),
    input: step,
    env: { PATH: root + ":" + process.env.PATH, RUNNER_TEMP: root },
  });
  assert.equal(readFileSync(join(root, "install"), "utf8"), "e2e --ignore-scripts\n");
});

test("E2E restores only exact filtered trees and updates only full installs", (t) => {
  const root = mkdtempSync(join(tmpdir(), "comma e2e-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const cache = join(root, "cache");
  const rules = join(root, "e2e-node-modules.sh");
  const script = join(root, "install-node-modules.sh");
  writeFileSync(script, readFileSync(installer));
  writeFileSync(
    rules,
    readFileSync(join(installer, "..", "e2e-node-modules.sh")),
  );
  writeFileSync(join(root, "electron-prefetch.sh"), 'echo electron >> "$LOG"');
  writeFileSync(join(root, "synch-snapshot.sh"), 'echo "$1 $2 $3" >> "$LOG"');
  const kept = [
    "node_modules/pkg/index.js",
    "clients/node_modules/local/with space.js",
    "node_modules/@electron-forge/plugin-vite/index.d.ts",
    "node_modules/@recappi/sdk/sdk.map",
    "node_modules/@neon-rs/load/index.d.mts",
    "node_modules/velopack/lib/index.map",
    "clients/apps/admin/node_modules/dep/index.js",
    "systems/station/node_modules/dep/index.d.ts",
  ];
  const omitted = [
    "node_modules/pkg/index.d.ts",
    "node_modules/pkg/index.d.mts",
    "clients/node_modules/local/bundle.map",
    "website/node_modules/dep/index.js",
    "systems/other/node_modules/dep/index.js",
    "observability/grafana/node_modules/dep/index.js",
    "resources/tool/node_modules/dep/index.js",
    "clients/apps/bft/node_modules/dep/index.js",
    ...[
      "@effect/tsgo-darwin-arm64",
      "@typescript",
      "workerd",
      "@cloudflare",
      "wrangler",
      "miniflare",
      "likec4",
      "@likec4",
    ].map((name) => `node_modules/${name}/tool`),
  ];
  writeFileSync(
    join(root, "pnpm"),
    `#!/bin/sh
set -eu
cd "$(git rev-parse --show-toplevel)"
if [ "$1" = install ]; then
  if [ -f node_modules/pkg/index.js ]; then
    test -f node_modules/pkg/index.d.ts
    echo update >> "$LOG"
  else
    echo install >> "$LOG"
  fi
  for path in ${[...kept, ...omitted].map((path) => `"${path}"`).join(" ")}; do
    mkdir -p "$(dirname "$path")"
    echo ok > "$path"
  done
  ln -sfn pkg node_modules/alias
else
  test -f node_modules/alias/index.js
  echo prepare >> "$LOG"
fi
`,
    { mode: 0o755 },
  );
  const run = (lock, scope = "e2e", event = "push") => {
    const repo = mkdtempSync(join(root, "guest-"));
    execFileSync("git", ["init", "-q", repo]);
    writeFileSync(join(repo, "pnpm-lock.yaml"), lock);
    mkdirSync(join(repo, "clients"));
    const log = join(repo, "calls");
    execFileSync("bash", [script, "--ignore-scripts"], {
      cwd: join(repo, "clients"),
      stdio: "pipe",
      env: {
        ...process.env,
        PATH: `${root}:${process.env.PATH}`,
        LOG: log,
        GITHUB_EVENT_NAME: event,
        GITHUB_REF: "refs/heads/main",
        COMMA_NODE_MODULES_CACHE: cache,
        COMMA_NODE_MODULES_SCOPE: scope,
        COMMA_NODE_MODULES_SNAPSHOTS: "1",
      },
    });
    return { repo, calls: readFileSync(log, "utf8").trim().split("\n") };
  };
  const archives = (scope) => readdirSync(join(cache, scope));
  const cold = run("one");
  const [first] = archives("e2e");
  assert.ok(cold.calls.includes("install"));
  assert.ok(cold.calls.includes(`save node-modules-e2e ${first.slice(0, -4)}`));
  assert.deepEqual(archives("main"), []);
  const hit = run("one", "e2e", "pull_request");
  assert.deepEqual(hit.calls, ["prepare", "electron"]);
  for (const path of kept) assert.ok(existsSync(join(hit.repo, path)), path);
  for (const path of omitted)
    assert.ok(!existsSync(join(hit.repo, path)), path);

  // A failed write must leave the previous snapshot usable, even with a limit of one.
  const previous = readFileSync(join(cache, "e2e", first));
  const dd = join(root, "dd");
  writeFileSync(dd, '#!/bin/sh\ncat >/dev/null\nexit 1\n', { mode: 0o755 });
  const failed = run("two");
  assert.ok(!failed.calls.some((call) => call.startsWith("save ")));
  assert.deepEqual(archives("e2e"), [first]);
  assert.deepEqual(readFileSync(join(cache, "e2e", first)), previous);
  rmSync(dd);

  const miss = run("two", "e2e", "pull_request");
  assert.ok(miss.calls.includes("install"));
  assert.ok(!miss.calls.includes("newest node-modules-e2e -"));
  assert.deepEqual(archives("e2e"), [first]);
  run("two", "");
  const full = archives("main");
  const fromFull = run("two");
  assert.ok(fromFull.calls.includes("prepare"));
  assert.ok(!fromFull.calls.includes("install"));
  assert.ok(!archives("e2e").includes(first));
  assert.equal(archives("e2e").length, 1);
  const [second] = archives("e2e");
  writeFileSync(rules, readFileSync(rules, "utf8").replace("*.map", "*.other"));
  run("two");
  assert.ok(!archives("e2e").includes(second));
  assert.ok(
    existsSync(join(run("two").repo, "clients/node_modules/local/bundle.map")),
  );
  assert.ok(run("three").calls.includes("update"));
  assert.deepEqual(archives("main"), full);
});

test("mobile guests share only core installs and compile catalogs at the repository root", (t) => {
  const root = mkdtempSync(join(tmpdir(), "comma core-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const cache = join(root, "cache");
  const script = join(root, "install-node-modules.sh");
  writeFileSync(script, readFileSync(installer));
  writeFileSync(join(root, "electron-prefetch.sh"), 'echo electron >> "$LOG"');
  writeFileSync(join(root, "synch-snapshot.sh"), 'echo "$1 $2 $3" >> "$LOG"');
  writeFileSync(
    join(root, "pnpm"),
    `#!/bin/sh
set -eu
test -f pnpm-lock.yaml
echo "$*" >> "$LOG"
if [ -n "$COMMA_I18N_CACHE" ]; then echo "$COMMA_I18N_CACHE" >> "$LOG"; fi
if [ "$1" = install ]; then
  if [ -f node_modules/scope ]; then cat node_modules/scope >> "$LOG"; fi
  mkdir -p node_modules
  echo "$COMMA_NODE_MODULES_SCOPE" > node_modules/scope
else
  test "$(cat node_modules/scope)" = core
fi
`,
    { mode: 0o755 },
  );
  const run = (guest, lock, extra = {}) => {
    const repo = join(root, guest);
    mkdirSync(join(repo, "clients"), { recursive: true });
    execFileSync("git", ["init", "-q", repo]);
    writeFileSync(join(repo, "pnpm-lock.yaml"), lock);
    const log = join(repo, "calls");
    execFileSync("bash", [script], {
      cwd: extra.COMMA_NODE_MODULES_SCOPE === "" ? repo : join(repo, "clients"),
      stdio: "pipe",
      env: {
        ...process.env,
        PATH: `${root}:${process.env.PATH}`,
        LOG: log,
        GITHUB_EVENT_NAME: "push",
        GITHUB_REF: "refs/heads/main",
        COMMA_NODE_MODULES_CACHE: cache,
        COMMA_NODE_MODULES_SCOPE: "core",
        COMMA_I18N_CACHE: "",
        ...extra,
      },
    });
    return readFileSync(log, "utf8").trim().split("\n");
  };
  const install =
    "install --frozen-lockfile --prefer-offline --ignore-scripts --filter @comma/core... --config.node-linker=isolated --config.public-hoist-pattern=@inlang/plugin-*";
  const compile = "--filter @comma/i18n compile";
  const catalogs = join(root, "comma-i18n-core");
  const archives = (scope) => readdirSync(join(cache, scope)).sort();
  const full = run("full", "a", { COMMA_NODE_MODULES_SCOPE: "" });
  const [main] = archives("main");
  assert.ok(full.includes("install --frozen-lockfile --prefer-offline"));
  assert.ok(!full.includes(catalogs));
  assert.ok(full.includes(`save node-modules-main ${main.slice(0, -4)}`));

  const cold = run("mobile", "a");
  const [first] = archives("core");
  assert.notEqual(first, main);
  const key = first.slice(0, -4);
  assert.deepEqual(cold, [
    `restore node-modules-core ${key}`,
    "newest node-modules-core -",
    install,
    compile,
    catalogs,
    `save node-modules-core ${key}`,
  ]);
  const branch = { GITHUB_EVENT_NAME: "pull_request" };
  assert.deepEqual(run("hit", "a", branch), [compile, catalogs]);
  const custom = join(root, "custom");
  assert.deepEqual(run("override", "a", { ...branch, COMMA_I18N_CACHE: custom }), [
    compile,
    custom,
  ]);
  const delta = run("delta", "b");
  const second = archives("core").find((name) => name !== first);
  const next = second.slice(0, -4);
  assert.deepEqual(delta, [
    `restore node-modules-core ${next}`,
    install,
    "core",
    compile,
    catalogs,
    `save node-modules-core ${next}`,
  ]);
  assert.deepEqual(archives("main"), [main]);
  assert.deepEqual(run("hosted", "b", { COMMA_NODE_MODULES_CACHE: "" }), [install, compile]);
  assert.throws(
    () => run("unknown", "b", { COMMA_NODE_MODULES_SCOPE: "bogus" }),
    /Unknown COMMA_NODE_MODULES_SCOPE: bogus/,
  );
});

test("a runner without the host-shared cache installs from the store and prefetches Electron", () => {
  const root = mkdtempSync(join(tmpdir(), "comma cold modules-"));
  try {
    const repo = join(root, "repo");
    mkdirSync(join(repo, "clients"), { recursive: true });
    writeFileSync(join(repo, "pnpm-lock.yaml"), "lock: 1");
    // The installed Electron, whose zip the prefetch asks the release for.
    const electron = join(repo, "clients/apps/electron/node_modules/electron");
    mkdirSync(electron, { recursive: true });
    writeFileSync(
      join(electron, "package.json"),
      JSON.stringify({ version: "45.0.0" }),
    );
    writeFileSync(
      join(electron, "checksums.json"),
      JSON.stringify({ "electron-v45.0.0-darwin-arm64.zip": "0".repeat(64) }),
    );
    execFileSync("git", ["init", "-q", repo]);
    // pnpm records each call; the release request records the prefetch and
    // fails, so nothing is downloaded. A Mac runner without free sudo.
    const bin = join(root, "bin");
    mkdirSync(bin);
    const log = join(root, "calls.log");
    writeFileSync(join(bin, "pnpm"), '#!/bin/sh\necho "pnpm $*" >> "$CALLS"\n', {
      mode: 0o755,
    });
    writeFileSync(
      join(bin, "curl"),
      '#!/bin/sh\necho electron-prefetch >> "$CALLS"\nexit 1\n',
      { mode: 0o755 },
    );
    writeFileSync(
      join(bin, "uname"),
      '#!/bin/sh\ncase "$1" in -m) echo arm64;; *) echo Darwin;; esac\n',
      { mode: 0o755 },
    );
    writeFileSync(join(bin, "sudo"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
    const install = (restored, ...args) => {
      writeFileSync(log, "");
      execFileSync("bash", [installer, ...args], {
        cwd: join(repo, "clients"),
        env: {
          ...process.env,
          PATH: `${bin}:${process.env.PATH}`,
          COMMA_NODE_MODULES_CACHE: "",
          CI: "true",
          COMMA_NODE_MODULES_RESTORED: restored,
          COMMA_ELECTRON_PREFETCH: "1",
          electron_config_cache: join(root, "electron-cache"),
          CALLS: log,
        },
      });
      return readFileSync(log, "utf8").trim().split("\n");
    };
    // Without dependency build scripts, the workspace's prepare runs once.
    const fromStore = [
      "pnpm install --frozen-lockfile --prefer-offline --ignore-scripts",
      "pnpm run --if-present prepare",
      "electron-prefetch",
    ];
    assert.deepEqual(install("", "--ignore-scripts"), fromStore);
    // A restore without pnpm metadata still needs an install.
    assert.deepEqual(install("true", "--ignore-scripts"), fromStore);
    mkdirSync(join(repo, "node_modules"));
    writeFileSync(join(repo, "node_modules/.modules.yaml"), "layoutVersion: 5");
    assert.deepEqual(install("true", "--ignore-scripts"), [
      "pnpm run --if-present prepare",
      "electron-prefetch",
    ]);
    assert.deepEqual(install("false", "--ignore-scripts"), fromStore);
    // With dependency scripts, pnpm install runs prepare itself.
    assert.deepEqual(install("true"), [
      "pnpm install --frozen-lockfile --prefer-offline",
      "electron-prefetch",
    ]);

    const manifest = join(repo, "clients/package.json");
    mkdirSync(join(repo, "clients/scripts"));
    writeFileSync(
      join(repo, "clients/scripts/prepare.mjs"),
      'import { appendFileSync } from "node:fs"; appendFileSync(process.env.CALLS, "generated\\n");',
    );
    const prepare =
      "node scripts/prepare.mjs && (sh ../scripts/git-hooks/install.sh 2>/dev/null || true)";
    writeFileSync(manifest, JSON.stringify({ scripts: { prepare } }));
    assert.deepEqual(install("true", "--ignore-scripts"), [
      "generated",
      "electron-prefetch",
    ]);
    writeFileSync(manifest, JSON.stringify({ scripts: { prepare: prepare + " && echo extra" } }));
    assert.deepEqual(install("true", "--ignore-scripts"), [
      "pnpm run --if-present prepare",
      "electron-prefetch",
    ]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a guest takes the npm mirror its LAN names, or its synch gateway's host, when it answers", async () => {
  const root = mkdtempSync(join(tmpdir(), "comma mirror-"));
  // The mirror runs in its own process: the selector below blocks this one.
  const server = spawn(
    process.execPath,
    [
      "-e",
      'const s = require("http").createServer((q, r) => r.end(q.url === "/-/ping" ? "{}" : "")); s.listen(0, "127.0.0.1", () => console.log(s.address().port));',
    ],
    { stdio: ["ignore", "pipe", "inherit"] },
  );
  try {
    const port = await new Promise((resolve) =>
      server.stdout.once("data", (data) => resolve(String(data).trim())),
    );
    const registry = (setup) => {
      const shared = join(root, setup, "cache");
      mkdirSync(shared, { recursive: true });
      const home = join(root, setup, "home");
      mkdirSync(home, { recursive: true });
      const env = join(root, `${setup}.env`);
      writeFileSync(env, "");
      return {
        shared,
        home,
        env,
        read: () =>
          readFileSync(env, "utf8").match(/^npm_config_registry=(.*)$/m)?.[1],
      };
    };
    const run = ({ shared, home, env }) =>
      execFileSync("bash", [selector, shared], {
        env: {
          ...process.env,
          HOME: home,
          RUNNER_OS: "macOS",
          RUNNER_NAME: "tokyo 1",
          RUNNER_TOOL_CACHE: join(home, "_tool"),
          GITHUB_ENV: env,
          GITHUB_OUTPUT: `${env}.output`,
        },
        stdio: "pipe",
      });
    // A host outside the synch cluster names its mirror beside its caches.
    const named = registry("named");
    writeFileSync(
      join(named.shared, "npm-mirror"),
      `http://127.0.0.1:${port}/\n`,
    );
    run(named);
    assert.equal(named.read(), `http://127.0.0.1:${port}/`);
    // Otherwise the mirror is on the host of the synch gateway; it does not answer here.
    const gateway = registry("gateway");
    mkdirSync(join(gateway.shared, "synch"));
    writeFileSync(
      join(gateway.shared, "synch", "s3.env"),
      "SYNCH_S3_ENDPOINT=http://127.0.0.2:9000\n",
    );
    run(gateway);
    assert.equal(gateway.read(), undefined);
  } finally {
    server.kill();
    rmSync(root, { recursive: true, force: true });
  }
});

test("the E2E snapshot key tracks native inputs and the installed toolchain", (t) => {
  const cwd = mkdtempSync(join(tmpdir(), "native key-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const script = fileURLToPath(
    new URL("../.github/scripts/e2e-native-key.sh", import.meta.url),
  );
  const bin = join(cwd, "node_modules/.bin");
  mkdirSync(bin, { recursive: true });
  for (const tool of ["sw_vers", "xcodebuild", "xcrun", "node-gyp"]) {
    writeFileSync(join(bin, tool), '#!/bin/sh\necho "$0 $* v1"\n', {
      mode: 0o755,
    });
  }
  const key = (env = {}) =>
    execFileSync("bash", [script], {
      cwd,
      stdio: "pipe",
      encoding: "utf8",
      env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, ...env },
    }).trim();
  const stage = (path, value) => {
    mkdirSync(join(cwd, path, ".."), { recursive: true });
    writeFileSync(join(cwd, path), value);
    execFileSync("git", ["add", "--", path], { cwd });
  };
  execFileSync("git", ["init", "-q"], { cwd });
  stage("README.md", "first");
  assert.throws(() => key(), /No tracked macOS native inputs/);
  const inputs = [
    "clients/apps/electron/native/macos/MenuBarHost/main.swift",
    "clients/apps/electron/native/macos/FileApplications/binding.gyp",
    "clients/apps/electron/native/macos/FontFamilies/src/font_families.mm",
    "clients/packages/chat-contract/generated/CommaChatWire.generated.swift",
  ];
  for (const path of inputs) stage(path, "original");
  const original = key();
  assert.match(original, /^e2e-macos-native-v1-[a-f0-9]{16}$/);
  assert.equal(key(), original);
  stage("README.md", "second");
  assert.equal(key(), original);
  for (const path of inputs) {
    stage(path, "changed");
    assert.notEqual(key(), original, path);
    stage(path, "original");
  }
  assert.notEqual(key({ COMMA_BUILD_FLAVOR: "staging-fixture" }), original);
  writeFileSync(join(bin, "xcodebuild"), "#!/bin/sh\necho Xcode-2\n");
  const upgraded = key();
  assert.notEqual(upgraded, original);
  writeFileSync(join(bin, "node-gyp"), "#!/bin/sh\necho v2\n");
  assert.notEqual(key(), upgraded);
});
