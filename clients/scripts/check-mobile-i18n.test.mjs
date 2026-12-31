import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { checkApple, checkAndroid, checkChineseTerms } from "./check-mobile-i18n.mjs";

const pendingCatalog = (value) =>
  JSON.stringify({
    sourceLanguage: "en",
    strings: {
      "…": {},
      Pending: { localizations: { "zh-Hans": { stringUnit: { value } } } },
    },
  });

const unit = (value) => ({ stringUnit: { value } });
const plural = (one, other) => ({
  variations: { plural: { one: unit(one), other: unit(other) } },
});
const teamCatalog = (en, zh) =>
  JSON.stringify({
    sourceLanguage: "en",
    strings: {
      "team_invites %@": { localizations: { en, "zh-Hans": zh } },
      team_name: { localizations: { en: unit("Team"), "zh-Hans": unit("团队") } },
    },
  });

test("Chinese messages keep product names and localize Comma Drive", () => {
  const messages = {
    Drive: "云盘的系统文件里的 Instructions.md",
    sources: "Google Drive、OneDrive、iCloud Drive、WeCom Drive 和 Cua Driver",
    save: "从 Google Drive 保存到 Drive。",
    files: [{ match: { "countPlural=*": "查看System Files" } }],
  };
  assert.deepEqual(checkChineseTerms(messages, "zh-CN.json"), [
    "zh-CN.json: use 云盘 or 系统文件 in save",
    "zh-CN.json: use 云盘 or 系统文件 in files",
  ]);
});

test("Apple checks Drive terms only in Chinese, including plural forms", () => {
  const en = plural("Drive", "System Files");
  assert.deepEqual(checkApple(teamCatalog(en, plural("云盘", "系统文件")), []), []);
  assert.equal(checkApple(pendingCatalog("Drive"), []).length, 1);
  const catalog = teamCatalog(en, plural("云盘", "System Files"));
  assert.equal(checkApple(catalog, []).length, 1);
});

test("Apple checks visible translations and symbolic lookups", () => {
  assert.deepEqual(checkApple(pendingCatalog("待处理"), []), []);
  assert.throws(() => checkApple("{", []), SyntaxError);
  assert.equal(checkApple(pendingCatalog(" "), []).length, 1);
  assert.equal(checkApple(pendingCatalog("请输入验证码"), []).length, 1);
  const lookup = 'String(localized: "task_requests_status_pending")';
  assert.equal(
    checkApple(pendingCatalog("待处理"), [["Requests.swift", lookup]]).length,
    1
  );
});

test("Android checks both directions, empty values and the default language", (t) => {
  const root = mkdtempSync(join(tmpdir(), "mobile-i18n-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  function put(folder, key, value) {
    const dir = join(root, folder);
    mkdirSync(dir, { recursive: true });
    writeFileSync(
      join(dir, "strings_home.xml"),
      `<resources><string name="${key}">${value}</string></resources>`
    );
  }
  put("values", "home", "Home");
  put("values-zh", "home", "首页");
  assert.deepEqual(checkAndroid(root), []);
  put("values-zh", "other", "其他");
  assert.equal(checkAndroid(root).length, 2);
  put("values-zh", "home", " ");
  assert.equal(checkAndroid(root).length, 1);
  put("values", "home", "首页");
  put("values-zh", "home", "Home");
  assert.equal(checkAndroid(root).length, 1);
  put("values", "home", "Home");
  writeFileSync(
    join(root, "values", "strings_extra.xml"),
    `<resources>
    <string name="brand" translatable="false">中文</string>
    <plurals name="files"><item quantity="one">File</item><item quantity="other"> </item></plurals>
  </resources>`
  );
  const errors = checkAndroid(root);
  assert.ok(errors.includes("Chinese in default string/brand"));
  assert.ok(errors.includes("Empty default plurals/files"));
});

test("Apple checks symbolic keys, interpolations and all plural forms", () => {
  const en = plural("%@ invite", "%@ invites");
  const zh = plural("%@ 份邀请", "%@ 份邀请");
  const lookup = String.raw`Text("team_invites \(name)")`;
  assert.deepEqual(checkApple(teamCatalog(en, zh), [["Team.swift", lookup]]), []);
  assert.deepEqual(checkApple(teamCatalog(undefined, zh), []), [
    "Missing English for team_invites %@",
  ]);
  assert.deepEqual(checkApple(teamCatalog(en, plural("邀请", " ")), []), [
    "Missing zh-Hans for team_invites %@",
  ]);
  const absent = String.raw`Text("cft_swarm_group_organization \(orgName)")`;
  assert.deepEqual(checkApple(teamCatalog(en, zh), [["Team.swift", absent]]), [
    "Team.swift: missing cft_swarm_group_organization %@",
  ]);
  const strings = { other_key: { localizations: { "zh-Hans": unit("其他") } } };
  assert.deepEqual(checkApple(JSON.stringify({ sourceLanguage: "en", strings }), []), [
    "Missing English for other_key",
  ]);
});

test("Android scans mixed resource files and reports all conflicts", (t) => {
  const root = mkdtempSync(join(tmpdir(), "mobile-i18n-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  function put(folder, name, body) {
    const dir = join(root, folder);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, name), `<resources>${body}</resources>`);
  }
  put(
    "values",
    "auth.xml",
    `
    <style name="Auth"><item name="textColor">#fff</item></style>
    <item type="id" name="email" />
    <string name="email">Email %1$s %2$d %%</string>
    <string name="app" translatable="false">Comma</string>`
  );
  put("values-zh", "auth.xml", '<string name="email">%2$d 邮箱 %1$s %%</string>');
  assert.deepEqual(checkAndroid(root), []);
  put("values-zh-rCN", "files.xml", '<string name="files">Google Drive</string>');
  assert.deepEqual(checkAndroid(root), []);
  put(
    "values-zh-rCN",
    "files.xml",
    '<string-array name="files"><item>Google</item><item>Drive</item></string-array>'
  );
  assert.deepEqual(checkAndroid(root), [
    "Android: use 云盘 or 系统文件 in values-zh-rCN/files.xml: string-array/files",
  ]);
  put("values-zh-rCN", "files.xml", '<string name="files">云盘</string>');
  put("values-en", "auth.xml", '<string name="email">Email</string>');
  put(
    "values-zh",
    "auth.xml",
    '<string name="email">邮箱 %1$d %2$s</string><string name="app">应用</string>'
  );
  put("values", "more.xml", '<string name="email">Duplicate</string>');
  const errors = checkAndroid(root);
  assert.equal(errors.length, 4);
  for (const problem of [
    "values-en",
    "duplicate or non-translatable string/email",
    "duplicate or non-translatable string/app",
    "Placeholder mismatch for string/email",
  ]) {
    assert.ok(
      errors.some((error) => error.includes(problem)),
      problem
    );
  }
});
