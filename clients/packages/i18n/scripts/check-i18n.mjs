import { access, readFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";
import { selectorShape } from "./catalog-shape.mjs";
import { ensureCompiled, hostCache, viteIsServer } from "./compiled-catalogs.mjs";

const require = createRequire(import.meta.url);
const sharedLocales = JSON.parse(
  await readFile(new URL("../../../shared/i18n/locales.json", import.meta.url), "utf8")
);
const inlangSettings = JSON.parse(
  await readFile(new URL("../project.inlang/settings.json", import.meta.url), "utf8")
);
if (
  sharedLocales.baseLocale !== inlangSettings.baseLocale ||
  JSON.stringify(sharedLocales.locales) !== JSON.stringify(inlangSettings.locales)
) {
  throw new Error(
    `clients/shared/i18n/locales.json (${JSON.stringify(sharedLocales)}) differs from ` +
      `clients/packages/i18n/project.inlang/settings.json (baseLocale=${JSON.stringify(inlangSettings.baseLocale)}, locales=${JSON.stringify(inlangSettings.locales)}).`
  );
}
const locales = sharedLocales.locales;
const pluginUrls = [
  pathToFileURL(require.resolve("@inlang/plugin-message-format")),
  pathToFileURL(require.resolve("@inlang/plugin-m-function-matcher")),
];
await Promise.all(pluginUrls.map((url) => access(url)));
const catalogs = await Promise.all(
  locales.map(async (locale) =>
    JSON.parse(
      await readFile(
        new URL(`../../../shared/i18n/messages/${locale}.json`, import.meta.url),
        "utf8"
      )
    )
  )
);

function entries(catalog) {
  if (!catalog || typeof catalog !== "object" || Array.isArray(catalog)) {
    throw new Error("Each i18n catalog must be an object.");
  }
  return new Map(Object.entries(catalog).filter(([key]) => key !== "$schema"));
}

function strings(value) {
  if (typeof value === "string") return [value];
  if (Array.isArray(value)) return value.flatMap(strings);
  if (value && typeof value === "object") return Object.values(value).flatMap(strings);
  return [];
}

function parameters(value) {
  return [
    ...new Set(
      strings(value).flatMap((text) =>
        [...text.matchAll(/\{\s*([\w]+)\s*\}/g)].map((match) => match[1])
      )
    ),
  ].toSorted();
}

// Exact, untranslated product names and input examples.
const unchanged = new Map([
  ["admin_org_swarms", "Agent Swarms"], // CFT product name
  ["settings_debug_quick_control_computer_engine_live_control", "Comma Live Control"], // Engine name
  ["coding_runtime_claude", "Claude Code"], // Runtime name
  ["admin_cmft_ws_tag_v2", "CMFT v2"], // Protocol version
  ["router_floating_title", "Comma Router"], // Product name
  ["doc_import_link_placeholder", "https://example.feishu.cn/docx/…"], // Literal input format
  ["admin_org_grant_start_hint", "YYYY-MM"], // Literal input format
  ["settings_new_task_title", "/new-task"], // Literal input format
  ["workspace_create_slug_placeholder", "your-team"], // Literal input format
  ["team_settings_invite_email_placeholder", "name@example.com"], // Literal input format
  ["personal_meeting_bot_url_placeholder", "https://meet.google.com/abc-defg-hij"], // Literal input format
  ["asc_tf_invite_placeholder", "name@example.com"], // Literal input format
  ["auth_email_placeholder", "name@example.com"], // Literal input format
  ["auth_email_address_placeholder", "name@example.com"], // Literal input format
  ["collab_guest_otp_email_placeholder", "name@example.com"], // Literal input format
  ["chat_browser_address_placeholder", "https://example.com"], // Literal input format
  ["settings_redeem_placeholder", "COMMA-XXXX-XXXX"], // Literal input format
  ["agent_request_login_code_placeholder", "123456"], // Literal input format
  ["asc_title", "App Store Connect"], // Apple service
  ["asc_view_xcode_cloud", "Xcode Cloud"], // Apple service
  ["asc_view_app_clips", "App Clip"], // Apple feature
]);
function wrongLanguage(key, en, zh) {
  if (Array.isArray(en)) {
    return en.some((variant, index) =>
      Object.entries(variant.match).some(([selector, text]) =>
        wrongLanguage(key, text, zh[index]?.match?.[selector])
      )
    );
  }
  const han = /\p{Script=Han}/u;
  if (han.test(en))
    return (
      en !== "简体中文" ||
      !["admin_language_chinese", "team_settings_language_zh"].includes(key)
    );
  const words = en.replace(/\{[^}]*\}/g, "").match(/[A-Za-z]+/g);
  return en === zh && words?.length >= 2 && unchanged.get(key) !== en;
}
const pluralExample = [{ match: { other: "{count} open tasks" } }];
if (
  !wrongLanguage("demo", pluralExample, pluralExample) ||
  !wrongLanguage("demo", "New widget", "New widget") ||
  !wrongLanguage("demo", "新建", "新建") ||
  wrongLanguage("demo", "New widget", "新建小组件") ||
  wrongLanguage("asc_title", "App Store Connect", "App Store Connect") ||
  wrongLanguage("admin_language_chinese", "简体中文", "简体中文")
)
  throw new Error("Language check self-test failed.");

function punctuationIssue(locale, value) {
  for (const text of strings(value)) {
    if (text.includes("...")) {
      return "uses ASCII '...' instead of single-character ellipsis '…'";
    }
    if (locale === "zh-CN") {
      if (/[「」]/.test(text)) {
        return "uses corner quotes 「」 instead of Simplified Chinese curved quotes “”";
      }
      const stripped = text.replace(/\{[^}]*\}/g, "").replace(/\d,\d{3}/g, "");
      if (/[\p{Script=Han}”」）],\s*|,\s*[\p{Script=Han}“（]/u.test(stripped)) {
        return "uses ASCII comma ',' in Chinese text instead of full-width '，'";
      }
      if (/请(输入|填写|选择|确认|点击)/u.test(stripped)) {
        return "uses redundant '请' before action verb in Chinese text";
      }
    }
  }
  return null;
}
if (
  !punctuationIssue("en", "Loading...") ||
  punctuationIssue("en", "Loading…") ||
  !punctuationIssue("zh-CN", "搜索中...") ||
  !punctuationIssue("zh-CN", "删除「任务」？") ||
  punctuationIssue("zh-CN", "删除“任务”？") ||
  !punctuationIssue("zh-CN", "连接已断开,会自动重试。") ||
  !punctuationIssue("zh-CN", "“插件”, 重新连接") ||
  !punctuationIssue("zh-CN", "已完成, 下一步") ||
  !punctuationIssue("zh-CN", "请输入有效的邮箱地址。") ||
  !punctuationIssue("zh-CN", "请选择一个模型。") ||
  punctuationIssue("zh-CN", "输入有效的邮箱地址。") ||
  punctuationIssue("zh-CN", "连接已断开，会自动重试。") ||
  punctuationIssue("zh-CN", "共 1,000 条记录") ||
  punctuationIssue("zh-CN", [{ match: { other: "共 {count} 项" } }])
)
  throw new Error("Punctuation check self-test failed.");

function zhWorkspaceIssue(key, value, enValue) {
  if (key.startsWith("admin_")) return null;
  const isWorkspaceEntry =
    key.toLowerCase().includes("workspace") ||
    strings(enValue).some((s) => /\bworkspaces?\b/i.test(s));
  for (const text of strings(value)) {
    const stripped = text.replace(/\{[^}]*\}/g, "").replace(/Condensed Workspace/g, "");
    if (/\bworkspace\b/i.test(stripped)) {
      return "uses bare English 'Workspace' in Chinese UI text instead of '工作区' / '团队工作区'";
    }
    if (/(工作空间|团队空间|公司工作空间|公司空间|个人空间|工位)/u.test(stripped)) {
      return "uses legacy Chinese workspace term instead of '工作区' / '团队工作区'";
    }
    if (isWorkspaceEntry && stripped.includes("空间")) {
      return "translates English 'workspace' as '空间' instead of '工作区' / '团队工作区'";
    }
  }
  return null;
}
if (
  !zhWorkspaceIssue("demo", "从你的 Team Workspace 选择") ||
  !zhWorkspaceIssue("demo", "credits 会加到当前 workspace。") ||
  !zhWorkspaceIssue("demo", "使用本 Workspace 的账号与额度。") ||
  !zhWorkspaceIssue("settings_group_your_workspace", "你的空间", "Your workspace") ||
  !zhWorkspaceIssue("workspace_create_submit", "创建空间", "Create workspace") ||
  !zhWorkspaceIssue("demo", "切换到个人空间", "Switch to personal") ||
  zhWorkspaceIssue("drive_spaces", "空间", "Spaces") ||
  zhWorkspaceIssue("settings_group_your_workspace", "你的工作区", "Your workspace") ||
  zhWorkspaceIssue("demo", "将加入 {workspace} 的“{chat}”") ||
  zhWorkspaceIssue("demo", "启用 Condensed Workspace") ||
  zhWorkspaceIssue("admin_demo", "Team Workspace")
)
  throw new Error("Chinese workspace check self-test failed.");

const source = entries(catalogs[0]);
const sourceKeys = [...source.keys()].toSorted();

for (const [index, locale] of locales.entries()) {
  const target = entries(catalogs[index]);
  const targetKeys = [...target.keys()].toSorted();
  if (JSON.stringify(sourceKeys) !== JSON.stringify(targetKeys)) {
    const missing = sourceKeys.filter((key) => !target.has(key));
    const extra = targetKeys.filter((key) => !source.has(key));
    throw new Error(
      `${locale} message keys differ from en (missing: ${missing.join(", ") || "none"}; extra: ${extra.join(", ") || "none"}).`
    );
  }
  for (const key of sourceKeys) {
    const value = target.get(key);
    const values = strings(value);
    if (locale === "zh-CN" && wrongLanguage(key, source.get(key), value))
      throw new Error("Check the English and Chinese translations for " + key);
    const issue = punctuationIssue(locale, value);
    if (issue) {
      throw new Error(`${locale}.${key} ${issue}.`);
    }
    if (locale === "zh-CN") {
      const wsIssue = zhWorkspaceIssue(key, value, source.get(key));
      if (wsIssue) {
        throw new Error(`${locale}.${key} ${wsIssue}.`);
      }
    }
    if (values.length === 0 || values.some((text) => !text.trim())) {
      throw new Error(`${locale}.${key} is empty.`);
    }
    if (
      JSON.stringify(parameters(source.get(key))) !== JSON.stringify(parameters(value))
    ) {
      throw new Error(`${locale}.${key} parameters differ from en.`);
    }
    if (
      JSON.stringify(selectorShape(source.get(key))) !==
      JSON.stringify(selectorShape(value))
    ) {
      throw new Error(`${locale}.${key} selector shape differs from en.`);
    }
  }
}

// As compile.mjs and a Vite build compile it, so none of them rewrites it.
console.log(
  `Message catalogs: ${await ensureCompiled({ isServer: viteIsServer, cache: hostCache() })}.`
);

const generated = await import(
  new URL(`../src/paraglide/messages.js?catalog-check=${Date.now()}`, import.meta.url)
    .href
);
const missingGenerated = sourceKeys.filter(
  (key) => typeof generated[key] !== "function"
);
if (missingGenerated.length > 0) {
  throw new Error(
    `Paraglide output is missing catalog messages: ${missingGenerated.join(", ")}.`
  );
}

console.log(
  `Validated and compiled ${sourceKeys.length} messages in ${locales.join(", ")}.`
);
