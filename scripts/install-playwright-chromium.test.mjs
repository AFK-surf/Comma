import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import {
  chmodSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import test from "node:test";
import { fileURLToPath } from "node:url";

const run = promisify(execFile);
const script = fileURLToPath(
  new URL("../.github/scripts/install-playwright-chromium.sh", import.meta.url)
);

const fonts = [
  "fonts-freefont-ttf",
  "fonts-ipafont-gothic",
  "fonts-tlwg-loma-otf",
  "fonts-unifont",
  "fonts-wqy-zenhei",
  "xfonts-encodings",
  "xfonts-scalable",
  "xfonts-utils",
];
const libraries = ["libasound2t64", "libnss3", "libx11-6", "xvfb"];

// What `playwright install-deps --dry-run chromium` (1.61) prints: exit 0 when
// nothing is missing, else exit 1 and the packages its APT simulation installs.
function report(missing) {
  if (missing.length === 0)
    return { stdout: "All system dependencies are installed.\n", rc: 0 };
  return {
    stdout: `Missing system dependencies (${missing.length}):\n${[...missing]
      .sort()
      .map((p) => `  ${p}`)
      .join("\n")}\n`,
    rc: 1,
  };
}
const noLists = {
  stdout: "",
  stderr:
    "Failed to install browser dependencies\nError: 'apt-get install -s' exited with code 100:\nE: Unable to locate package libasound2t64\n",
  rc: 1,
};

const installDryRun = `Chrome Headless Shell 149.0.7827.55 (playwright chromium-headless-shell v1228)
  Install location:    /home/runner/.cache/ms-playwright/chromium_headless_shell-1228
  Download url:        https://cdn.playwright.dev/builds/cft/149.0.7827.55/linux64/chrome-headless-shell-linux64.zip

FFmpeg (playwright ffmpeg v1011)
  Install location:    /home/runner/.cache/ms-playwright/ffmpeg-1011
  Download url:        https://cdn.playwright.dev/dbazure/download/playwright/builds/ffmpeg/1011/ffmpeg-linux.zip
`;

function executable(path, body) {
  writeFileSync(path, `#!/bin/sh\n${body}`);
  chmodSync(path, 0o755);
}

// A runner with stub sudo, apt-get, dpkg-query, index update and Playwright.
// Each stub records its call in calls.log. `reports` are the successive
// install-deps dry-run answers.
async function runner(
  t,
  {
    platform = "Linux",
    installed = [],
    reports = [],
    aptFails = [],
    updateFails = false,
    mode = "install",
    debCache = undefined,
    cachedDebs = {},
    cachedManifest = undefined,
    downloadedDebs = {},
    dpkgFails = false,
    dpkgInstalls = true,
  }
) {
  const dir = mkdtempSync(join(tmpdir(), "install-playwright-chromium-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bin = join(dir, "bin");
  const answers = join(dir, "reports");
  mkdirSync(bin);
  mkdirSync(answers);
  const log = join(dir, "calls.log");
  writeFileSync(log, "");
  const installedFile = join(dir, "installed");
  writeFileSync(installedFile, installed.map((p) => `${p}\n`).join(""));
  reports.forEach((answer, i) => {
    writeFileSync(join(answers, `${i + 1}.out`), answer.stdout);
    writeFileSync(join(answers, `${i + 1}.err`), answer.stderr ?? "");
    writeFileSync(join(answers, `${i + 1}.rc`), String(answer.rc));
  });
  writeFileSync(join(dir, "install-dry-run"), installDryRun);

  let debCacheDir = "";
  if (debCache) {
    debCacheDir = join(dir, "deb-cache");
    mkdirSync(debCacheDir, { recursive: true });
    for (const [fileName, pkgName] of Object.entries(cachedDebs)) {
      writeFileSync(join(debCacheDir, fileName), pkgName);
    }
    if (cachedManifest !== undefined) {
      writeFileSync(
        join(debCacheDir, "missing.list"),
        Array.isArray(cachedManifest)
          ? cachedManifest.map((p) => `${p}\n`).join("")
          : cachedManifest
      );
    }
  }
  const downloadedMapFile = join(dir, "downloaded-debs");
  writeFileSync(
    downloadedMapFile,
    Object.entries(downloadedDebs)
      .map(([fileName, pkgName]) => `${fileName}\t${pkgName}\n`)
      .join("")
  );

  executable(join(bin, "sudo"), `echo "sudo $*" >> "${log}"\nexec "$@"\n`);
  executable(
    join(bin, "dpkg-deb"),
    `if [ "$1" = "-f" ] && [ "$3" = "Package" ] && [ -f "$2" ] && [ -s "$2" ]; then
  cat "$2"
  exit 0
fi
exit 1
`
  );
  executable(
    join(bin, "dpkg"),
    `echo "dpkg DEBIAN_FRONTEND=$DEBIAN_FRONTEND NEEDRESTART_MODE=$NEEDRESTART_MODE $*" >> "${log}"
if [ "${dpkgFails ? "1" : "0"}" = "1" ]; then exit 1; fi
if [ "${dpkgInstalls ? "1" : "0"}" = "1" ]; then
  for arg in "$@"; do
    case "$arg" in
      *.deb) cat "$arg" >> "${installedFile}"; printf '\\n' >> "${installedFile}" ;;
    esac
  done
fi
exit 0
`
  );
  executable(
    join(bin, "apt-get"),
    `echo "apt-get DEBIAN_FRONTEND=$DEBIAN_FRONTEND NEEDRESTART_MODE=$NEEDRESTART_MODE $*" >> "${log}"
${aptFails.map((flag) => `case " $* " in *" ${flag} "*) exit 100 ;; esac`).join("\n")}
stage=""
for arg in "$@"; do
  case "$arg" in
    Dir::Cache::archives=*) stage="\${arg#Dir::Cache::archives=}" ;;
  esac
done
if [ -n "$stage" ] && [ -s "${downloadedMapFile}" ]; then
  while IFS=$(printf '\\t') read -r fname pkg; do
    [ -n "$fname" ] || continue
    printf '%s' "$pkg" > "$stage/$fname"
  done < "${downloadedMapFile}"
fi
exit 0
`
  );
  executable(
    join(bin, "dpkg-query"),
    `for p; do :; done
base="\${p%%:*}"
if grep -qx "$p" "${installedFile}" || grep -qx "$base" "${installedFile}"; then printf 'install ok installed'; exit 0; fi
echo "dpkg-query: no packages found matching $p" >&2
exit 1
`
  );
  executable(
    join(dir, "apt-update"),
    `echo "apt-update $*" >> "${log}"\nexit ${updateFails ? 100 : 0}\n`
  );
  executable(
    join(bin, "playwright"),
    `echo "playwright $*" >> "${log}"
case "$*" in
  "install-deps --dry-run chromium")
    n=$(( $(cat "${join(dir, "count")}" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "${join(dir, "count")}"
    cat "${answers}/$n.out"
    cat "${answers}/$n.err" >&2
    exit "$(cat "${answers}/$n.rc")"
    ;;
  "install --dry-run --only-shell chromium") cat "${join(dir, "install-dry-run")}" ;;
esac
exit 0
`
  );

  const { stdout } = await run("bash", [script, mode, "playwright"], {
    env: {
      PATH: `${bin}:/usr/bin:/bin`,
      APT_UPDATE_SCRIPT: join(dir, "apt-update"),
      PLAYWRIGHT_INSTALL_OS: platform,
      ...(debCacheDir ? { PLAYWRIGHT_DEB_CACHE_DIR: debCacheDir } : {}),
    },
  });
  const calls = readFileSync(log, "utf8").trim().split("\n").filter(Boolean);
  return { calls, stdout, debCacheDir };
}

const aptInstalls = (calls) => calls.filter((c) => c.startsWith("apt-get "));
const dpkgInstalls = (calls) => calls.filter((c) => c.startsWith("dpkg "));
const updates = (calls) => calls.filter((c) => c.startsWith("apt-update"));

test("installs nothing from APT when Playwright reports no missing package", async (t) => {
  const { calls } = await runner(t, { reports: [report([])] });
  assert.deepEqual(updates(calls), []);
  assert.deepEqual(aptInstalls(calls), []);
  assert.equal(calls.at(-1), "playwright install --only-shell chromium");
});

test("installs only the missing packages, without upgrades, recommends or extra indexes", async (t) => {
  // The lists are newer than the image: the simulation lists installed libraries for upgrade.
  const { calls } = await runner(t, {
    installed: libraries,
    reports: [report([...fonts, ...libraries])],
  });
  assert.deepEqual(updates(calls), [
    "apt-update -o Acquire::Languages=none -o Acquire::IndexTargets::deb::DEP-11::DefaultEnabled=false -o Acquire::IndexTargets::deb::CNF::DefaultEnabled=false",
  ]);
  assert.deepEqual(aptInstalls(calls), [
    `apt-get DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l install -y --no-upgrade --no-install-recommends ${[...fonts].sort().join(" ")}`,
  ]);
  assert.ok(calls.indexOf(updates(calls)[0]) < calls.indexOf(aptInstalls(calls)[0]));
  assert.equal(calls.at(-1), "playwright install --only-shell chromium");
});

test("reads the report through pnpm --filter, which adds its own lines", async (t) => {
  const answer = report(["fonts-unifont", "xfonts-scalable"]);
  answer.stdout +=
    "undefined\n/home/runner/work/Cue/Cue/website:\n ERR_PNPM_RECURSIVE_EXEC_FIRST_FAIL  Command failed with exit code 1: playwright install-deps --dry-run chromium\n";
  const { calls } = await runner(t, { reports: [answer] });
  assert.deepEqual(aptInstalls(calls), [
    "apt-get DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l install -y --no-upgrade --no-install-recommends fonts-unifont xfonts-scalable",
  ]);
});

test("installs with upgrades when the install without them fails", async (t) => {
  const { calls } = await runner(t, {
    reports: [report(["fonts-unifont"])],
    aptFails: ["--no-upgrade"],
  });
  assert.deepEqual(aptInstalls(calls), [
    "apt-get DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l install -y --no-upgrade --no-install-recommends fonts-unifont",
    "apt-get DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l install -y --no-install-recommends fonts-unifont",
  ]);
  assert.equal(calls.at(-1), "playwright install --only-shell chromium");
});

test("fails when APT cannot install the missing packages at all", async (t) => {
  await assert.rejects(
    runner(t, { reports: [report(["fonts-unifont"])], aptFails: ["install"] }),
    (error) => error.code !== 0
  );
});

test("updates the package lists once when the image has none to simulate with", async (t) => {
  const { calls } = await runner(t, { reports: [noLists, report(["fonts-unifont"])] });
  assert.equal(updates(calls).length, 1);
  assert.deepEqual(aptInstalls(calls), [
    "apt-get DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l install -y --no-upgrade --no-install-recommends fonts-unifont",
  ]);
});

for (const [name, answer] of [
  ["an APT error", noLists],
  [
    "a report without its count",
    { stdout: "Missing system dependencies:\n  fonts-unifont\n", rc: 1 },
  ],
  [
    "a count that does not match",
    { stdout: "Missing system dependencies (2):\n  fonts-unifont\n", rc: 1 },
  ],
  [
    "a word that is no package name",
    { stdout: "Missing system dependencies (1):\n  $(reboot)\n", rc: 1 },
  ],
  ["an empty report", { stdout: "", rc: 0 }],
]) {
  test(`runs playwright install-deps on ${name}`, async (t) => {
    const { calls } = await runner(t, { reports: [answer, answer] });
    assert.deepEqual(aptInstalls(calls), []);
    assert.ok(calls.includes("playwright install-deps chromium"));
    assert.equal(calls.at(-1), "playwright install --only-shell chromium");
  });
}

for (const [name, reports] of [
  ["before it asks again", [noLists, report(["fonts-unifont"])]],
  ["before it installs the missing packages", [report(["fonts-unifont"])]],
]) {
  test(`runs playwright install-deps when the package lists fail to update ${name}`, async (t) => {
    const { calls } = await runner(t, { reports, updateFails: true });
    assert.equal(updates(calls).length, 1);
    assert.deepEqual(aptInstalls(calls), []);
    assert.deepEqual(calls.slice(-2), [
      "playwright install-deps chromium",
      "playwright install --only-shell chromium",
    ]);
  });
}

test("installs only the browser off Linux", async (t) => {
  const { calls } = await runner(t, { platform: "Darwin", reports: [report(fonts)] });
  assert.deepEqual(calls, ["playwright install --only-shell chromium"]);
});

test("names the cache by the browser builds Playwright installs", async (t) => {
  const { stdout, calls } = await runner(t, { mode: "cache-key" });
  const arch = (await run("uname", ["-m"])).stdout.trim();
  assert.equal(
    stdout,
    `ms-playwright-v1-Linux-${arch}-chromium_headless_shell-1228-ffmpeg-1011\n`
  );
  assert.deepEqual(calls, ["playwright install --dry-run --only-shell chromium"]);
});

test("installs missing packages and cached transitive dependencies from the .deb cache without apt-get", async (t) => {
  const { calls } = await runner(t, {
    reports: [report(["fonts-unifont", "xfonts-scalable:amd64"])],
    debCache: true,
    cachedDebs: {
      "fonts-unifont_15.deb": "fonts-unifont",
      "unifont-data_15.deb": "unifont-data",
      "xfonts-scalable_1.deb": "xfonts-scalable",
    },
  });
  assert.deepEqual(updates(calls), []);
  assert.deepEqual(aptInstalls(calls), []);
  assert.equal(dpkgInstalls(calls).length, 1);
  assert.match(
    dpkgInstalls(calls)[0],
    /^dpkg DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l -i .*fonts-unifont_15\.deb .*unifont-data_15\.deb .*xfonts-scalable_1\.deb$/
  );
  assert.equal(calls.at(-1), "playwright install --only-shell chromium");
});

test("captures missing packages and transitive .deb dependencies on a --no-upgrade miss, clearing stale files", async (t) => {
  const { calls, debCacheDir } = await runner(t, {
    reports: [report(["fonts-unifont", "xfonts-scalable"])],
    debCache: true,
    cachedDebs: {
      "stale-package_0.deb": "stale-package",
    },
    downloadedDebs: {
      "fonts-unifont_15.deb": "fonts-unifont",
      "unifont-data_15.deb": "unifont-data",
      "xfonts-scalable_1.deb": "xfonts-scalable",
      "corrupt_0.deb": "",
    },
  });
  assert.equal(dpkgInstalls(calls).length, 0);
  assert.equal(updates(calls).length, 1);
  assert.equal(aptInstalls(calls).length, 1);
  assert.match(
    aptInstalls(calls)[0],
    /-o APT::Keep-Downloaded-Packages=true -o Dir::Cache::archives=\S+ install -y --no-upgrade --no-install-recommends fonts-unifont xfonts-scalable$/
  );
  assert.equal(readFileSync(join(debCacheDir, "fonts-unifont_15.deb"), "utf8"), "fonts-unifont");
  assert.equal(readFileSync(join(debCacheDir, "unifont-data_15.deb"), "utf8"), "unifont-data");
  assert.equal(readFileSync(join(debCacheDir, "xfonts-scalable_1.deb"), "utf8"), "xfonts-scalable");
  assert.equal(
    readFileSync(join(debCacheDir, "missing.list"), "utf8"),
    "fonts-unifont\nxfonts-scalable\n"
  );
  assert.throws(() => readFileSync(join(debCacheDir, "stale-package_0.deb")));
  assert.throws(() => readFileSync(join(debCacheDir, "corrupt_0.deb")));
});

test("does not write the .deb cache when apt-get falls back to installing with upgrades", async (t) => {
  const { calls, debCacheDir } = await runner(t, {
    reports: [report(["fonts-unifont"])],
    debCache: true,
    cachedManifest: ["stale-package"],
    aptFails: ["--no-upgrade"],
    downloadedDebs: {
      "fonts-unifont_15.deb": "fonts-unifont",
      "upgraded-lib_2.deb": "upgraded-lib",
    },
  });
  assert.equal(aptInstalls(calls).length, 2);
  assert.throws(() => readFileSync(join(debCacheDir, "fonts-unifont_15.deb")));
  assert.throws(() => readFileSync(join(debCacheDir, "upgraded-lib_2.deb")));
  assert.equal(readFileSync(join(debCacheDir, "missing.list"), "utf8"), "stale-package\n");
  assert.equal(calls.at(-1), "playwright install --only-shell chromium");
});

test("falls back to apt-get without dpkg when the .deb cache is incomplete", async (t) => {
  const { calls, debCacheDir } = await runner(t, {
    reports: [report(["fonts-unifont", "xfonts-scalable"])],
    debCache: true,
    cachedDebs: { "fonts-unifont_15.deb": "fonts-unifont" },
    downloadedDebs: {
      "fonts-unifont_15.deb": "fonts-unifont",
      "xfonts-scalable_1.deb": "xfonts-scalable",
    },
  });
  assert.deepEqual(dpkgInstalls(calls), []);
  assert.equal(updates(calls).length, 1);
  assert.equal(aptInstalls(calls).length, 1);
  assert.match(aptInstalls(calls)[0], / install -y --no-upgrade --no-install-recommends fonts-unifont xfonts-scalable$/);
  assert.equal(readFileSync(join(debCacheDir, "xfonts-scalable_1.deb"), "utf8"), "xfonts-scalable");
});

test("falls back to apt-get -f when dpkg -i from the .deb cache fails", async (t) => {
  const { calls, stdout } = await runner(t, {
    reports: [report(["fonts-unifont"])],
    debCache: true,
    cachedDebs: { "fonts-unifont_15.deb": "fonts-unifont" },
    dpkgFails: true,
    downloadedDebs: { "fonts-unifont_15.deb": "fonts-unifont" },
  });
  assert.equal(dpkgInstalls(calls).length, 1);
  assert.equal(updates(calls).length, 1);
  assert.match(
    aptInstalls(calls)[0],
    / install -y -f --no-upgrade --no-install-recommends fonts-unifont$/
  );
  assert.match(stdout, /::warning::dpkg -i from cache failed; falling back to apt-get/);
  assert.equal(calls.at(-1), "playwright install --only-shell chromium");
});

test("falls back to apt-get -f when a package is still missing after dpkg -i exits 0", async (t) => {
  const { calls, stdout } = await runner(t, {
    reports: [report(["fonts-unifont"])],
    debCache: true,
    cachedDebs: { "fonts-unifont_15.deb": "fonts-unifont" },
    dpkgInstalls: false,
    downloadedDebs: { "fonts-unifont_15.deb": "fonts-unifont" },
  });
  assert.equal(dpkgInstalls(calls).length, 1);
  assert.equal(updates(calls).length, 1);
  assert.match(
    aptInstalls(calls)[0],
    / install -y -f --no-upgrade --no-install-recommends fonts-unifont$/
  );
  assert.match(
    stdout,
    /::warning::fonts-unifont is not installed after dpkg -i; falling back to apt-get/
  );
  assert.equal(calls.at(-1), "playwright install --only-shell chromium");
});

test("skips apt-update when APT has no lists and missing.list matches cached .deb files", async (t) => {
  const { calls } = await runner(t, {
    reports: [noLists],
    debCache: true,
    cachedManifest: ["fonts-unifont", "xfonts-scalable:amd64"],
    cachedDebs: {
      "fonts-unifont_15.deb": "fonts-unifont",
      "unifont-data_15.deb": "unifont-data",
      "xfonts-scalable_1.deb": "xfonts-scalable",
    },
  });
  assert.deepEqual(updates(calls), []);
  assert.deepEqual(aptInstalls(calls), []);
  assert.equal(dpkgInstalls(calls).length, 1);
  assert.equal(
    calls.filter((c) => c === "playwright install-deps --dry-run chromium").length,
    1
  );
  assert.equal(calls.at(-1), "playwright install --only-shell chromium");
});

for (const [name, cachedManifest] of [
  ["missing", undefined],
  ["empty", ""],
  ["invalid", "fonts-unifont\n$(reboot)\n"],
]) {
  test(`updates APT lists when missing.list is ${name}, then reuses valid .deb files`, async (t) => {
    const { calls } = await runner(t, {
      reports: [noLists, report(["fonts-unifont"])],
      debCache: true,
      cachedManifest,
      cachedDebs: { "fonts-unifont_15.deb": "fonts-unifont" },
    });
    assert.equal(updates(calls).length, 1);
    assert.equal(dpkgInstalls(calls).length, 1);
    assert.deepEqual(aptInstalls(calls), []);
    assert.equal(calls.at(-1), "playwright install --only-shell chromium");
  });
}

test("updates APT lists when every package in missing.list is already installed", async (t) => {
  const { calls } = await runner(t, {
    installed: ["fonts-unifont"],
    reports: [noLists, report(["fonts-unifont", "xfonts-scalable"])],
    debCache: true,
    cachedManifest: ["fonts-unifont"],
    cachedDebs: { "fonts-unifont_15.deb": "fonts-unifont" },
    downloadedDebs: { "xfonts-scalable_1.deb": "xfonts-scalable" },
  });
  assert.equal(updates(calls).length, 1);
  assert.deepEqual(dpkgInstalls(calls), []);
  assert.match(
    aptInstalls(calls)[0],
    / install -y --no-upgrade --no-install-recommends xfonts-scalable$/
  );
});

test("falls back to apt-update and authoritative apt-get without retrying dpkg when offline cache is incomplete", async (t) => {
  const { calls, debCacheDir } = await runner(t, {
    reports: [noLists, report(["fonts-unifont", "xfonts-scalable"])],
    debCache: true,
    cachedManifest: ["fonts-unifont", "xfonts-scalable"],
    cachedDebs: { "fonts-unifont_15.deb": "fonts-unifont" },
    downloadedDebs: {
      "fonts-unifont_15.deb": "fonts-unifont",
      "xfonts-scalable_1.deb": "xfonts-scalable",
    },
  });
  assert.deepEqual(dpkgInstalls(calls), []);
  assert.equal(updates(calls).length, 1);
  assert.match(
    aptInstalls(calls)[0],
    / install -y --no-upgrade --no-install-recommends fonts-unifont xfonts-scalable$/
  );
  assert.equal(
    readFileSync(join(debCacheDir, "missing.list"), "utf8"),
    "fonts-unifont\nxfonts-scalable\n"
  );
});

test("falls back to apt-update and authoritative apt-get -f once when offline dpkg -i fails", async (t) => {
  const { calls, stdout } = await runner(t, {
    reports: [noLists, report(["fonts-unifont", "xfonts-scalable"])],
    debCache: true,
    cachedManifest: ["fonts-unifont"],
    cachedDebs: { "fonts-unifont_15.deb": "fonts-unifont" },
    dpkgFails: true,
    downloadedDebs: {
      "fonts-unifont_15.deb": "fonts-unifont",
      "xfonts-scalable_1.deb": "xfonts-scalable",
    },
  });
  assert.equal(dpkgInstalls(calls).length, 1);
  assert.equal(updates(calls).length, 1);
  assert.match(
    aptInstalls(calls)[0],
    / install -y -f --no-upgrade --no-install-recommends fonts-unifont xfonts-scalable$/
  );
  assert.match(stdout, /::warning::dpkg -i from cache failed; falling back to apt-get/);
  assert.equal(calls.at(-1), "playwright install --only-shell chromium");
});
