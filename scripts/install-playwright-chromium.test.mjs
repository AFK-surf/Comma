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
  writeFileSync(join(dir, "installed"), installed.map((p) => `${p}\n`).join(""));
  reports.forEach((answer, i) => {
    writeFileSync(join(answers, `${i + 1}.out`), answer.stdout);
    writeFileSync(join(answers, `${i + 1}.err`), answer.stderr ?? "");
    writeFileSync(join(answers, `${i + 1}.rc`), String(answer.rc));
  });
  writeFileSync(join(dir, "install-dry-run"), installDryRun);

  executable(join(bin, "sudo"), `echo "sudo $*" >> "${log}"\nexec "$@"\n`);
  executable(
    join(bin, "apt-get"),
    `echo "apt-get DEBIAN_FRONTEND=$DEBIAN_FRONTEND NEEDRESTART_MODE=$NEEDRESTART_MODE $*" >> "${log}"
${aptFails.map((flag) => `case " $* " in *" ${flag} "*) exit 100 ;; esac`).join("\n")}
exit 0
`
  );
  executable(
    join(bin, "dpkg-query"),
    `for p; do :; done
if grep -qx "$p" "${join(dir, "installed")}"; then printf 'install ok installed'; exit 0; fi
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
    },
  });
  const calls = readFileSync(log, "utf8").trim().split("\n").filter(Boolean);
  return { calls, stdout };
}

const aptInstalls = (calls) => calls.filter((c) => c.startsWith("apt-get "));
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
