---
name: browser-use
description: Do the task on websites in the Comma in-app browser on the user's computer (via env.exec with comma run / comma call in-app-browser). Use when the user tags /browser-use or when a web task needs the user's local Comma in-app browser.
metadata:
  displayName: Browser use
workspace_capability: local_computers
---

# Browser use

Do this task in the Comma in-app browser. It runs in the user's Comma desktop app, from the user's own network and logins.

1. Resolve the initiating Message's client device and its Comma environment with `device.list` and `device.get`. Run commands below with `env.exec`.
2. **Default workflow — batch everything in one `comma run - <<'JS'` script** to minimize turns. Intermediate actions (`goto`/`fill`/`click`/`selectOption`/`press`/`scroll`/`wait`/`waitForSelector`) default to `observe: false` (skipping 6 KB snapshots; pass `{ observe: true }` if you need a single-step receipt snapshot); take a single `snapshot()` or `evaluate()` at the end when you need to read the result.

```bash
comma run - <<'JS'
const tabs = await browser.tabs();
const tab = tabs.find(t => t.url.includes("example.com"))?.tab
  ?? await browser.open("https://example.com");

await tab.fill('role=textbox[name="Email"]', "user@example.com");
await tab.selectOption("#plan", "Pro");
await tab.click('role=button[name="Continue"]');
await tab.waitForSelector(".confirmation");

const summary = await tab.evaluate(() => ({
  title: document.title,
  items: [...document.querySelectorAll(".row")].map(r => r.textContent?.trim()),
}));
return { tabId: tab.id, url: tab.url, summary };
JS
```

3. **Fast patterns in `comma run`**:
   - **Reuse existing tabs** via `await browser.tabs()` instead of repeatedly opening and closing tabs.
   - **Structured extraction & calculation**: use `await tab.evaluate((arg) => ..., arg)` (or `await tab.fetch(url)` for same-origin/cookie JSON/HTML) instead of paging through large text snapshots.
   - **Parallel multi-URL reads**: open or reuse tabs and run `await Promise.all(urls.map(async (u) => { const t = await browser.open(u); const data = await t.evaluate(() => document.title); await t.close(); return data; }))`.
   - **Compact observation when exploring**: call `await tab.snapshot({ interactiveOnly: true })` or `await tab.snapshot({ diff: true })`; targets accept `e12`, `@12`, `loc=css:#id`, `loc=role:button:Save`, `loc=href:/path`, `text=...`, `role=...`, or CSS selectors.
   - **Tab state summary**: `comma run` automatically returns a lightweight `tabs` summary of open tabs touched during the script so you rarely need an extra `browser.tabs()` round.
   - **Globals**: `browser` (`tabs()`, `open(url)`, `tab(tabId)`), `call(module, api, input?)`, `log(...)`, `sleep(ms)`, `help()`. Each `tab` exposes `goto`/`navigate`, `click`, `fill`, `selectOption`/`select`, `press`, `scroll`, `wait`, `waitForSelector`, `waitForURL`, `waitForFunction`, `actions`, `dialog`, `snapshot`, `evaluate`/`eval`, `fetch`, `screenshot`, and `close`.

4. **Safety, dialogs, and human takeover (mandatory)**:
   - A receipt with `dialog` means a JavaScript dialog is open. Answer it with `tab.dialog("accept" | "dismiss", promptText?)` (or `comma call in-app-browser dialog`).
   - When the site needs the user (a sign-in, a captcha, a payment confirmation), ask the user to do that step in the Comma browser tab, then continue.
   - If any command or script returns error `user_took_control`, stop calling browser commands on that tab immediately and wait until the user returns control; once control is returned, call `snapshot` first because the page may have changed.
   - When the task is done, close each tab you opened (`await tab.close()` or `comma call in-app-browser close-tab --json '{"tabId":"..."}'`). Do not close tabs that the user opened.
   - Use the in-app browser for this task, not the cloud `browser.*` tools or `web.search`.
   - If Comma reports that permission is required, ask the user to turn on Allow operations in Settings > Devices.
   - If no Comma desktop environment is available, tell the user to open the Comma desktop app. Do not do the task another way without asking.

## Single-step reference (`comma call`)
Use `comma call in-app-browser <api> --json '...'` only for quick one-off commands (skip `comma describe in-app-browser` unless a call fails with a schema error):
- `open-tab`: `{"url":"https://..."}` → `{target: {tabId, title, url, visible}}`
- `close-tab`: `{"tabId":"..."}`
- `list-targets`: `{}` → `{targets: [{tabId, title, url, visible}, ...]}`
- `snapshot`: `{"tabId":"...","scope?":"viewport"|"full"|"subtree","ref?":"e12","interactiveOnly?":true,"maxChars?":12000}`
- `actions` (up to 10 steps): `{"tabId":"...","observe?":false,"steps":[{"op":"navigate"|"click"|"fill"|"select"|"press"|"scroll"|"wait",...}]}`
- Single-step actions (`navigate`, `click`, `fill`, `select`, `press`, `scroll`, `wait`): take `tabId`, optional `observe: false`, and step fields (`url`, `ref`/`target`, `text`, `value`, `key`, `x`/`y`, `selector`, `urlContains`, `timeoutMs`).
- `dialog`: `{"tabId":"...","action":"accept"|"dismiss","promptText?":"..."}`
- `capture-screenshot`: `{"tabId":"..."}` (use only when visual layout or canvas cannot be read from `snapshot`)
