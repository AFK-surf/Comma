---
name: computer-use
description: Do the task in apps on the user's computer with env.computer_use in background mode. Use when the user tags /computer-use.
metadata:
  displayName: Computer use
workspace_capability: local_computers
---

# Computer use

Do this task with `env.computer_use` on the user's computer (background mode). You do **not** need to call `action="help"` first.

## Workflow
1. Select the user's environment with `capabilities.computer_use_tool=true` (reuse known `device_id`/`environment`; otherwise use `device.list` / `device.get`).
2. Start the session directly: `action="start"`, `args={mode: "background", apps: ["<AppName>"], title: "<short task>"}` (if permissions are missing, check `permissions-status` / `open-permission-flow`).
   On macOS, target app windows launch silently in the background onto an isolated virtual desktop with a live Notch preview and AI cursor, keeping the user's primary screen, pointer and keyboard free. NEVER activate or foreground target apps via `env.exec` (`open -a` or AppleScript `activate`).
3. Inspect once: `action="get_app_state"`, `args={app: "<AppName>", window_title?: "..."}` -> returns `snapshot_id`, full `<app_state>`, and initial screenshot.
4. **Batch or script multi-step interactions** to minimize LLM turns:
   - Use `action="actions"`, `args={snapshot_id, steps: [{op, ...}, ...]}` for deterministic sequences (up to 20 steps settled once; ops: `click`, `type_text`, `set_value`, `press_key`, `scroll`, `perform_secondary_action`, `drag`, `wait` `{ms}`).
   - Use `action="script"`, `args={code: "...", timeout_ms?: 30000}` when you need loops, branching, scrolling until a condition, or collecting structured data across multiple views in one turn (isolated JS runtime with global `cua` auto-tracking `cua.lastSnapshotId`/`cua.lastText`: `getAppState`, `click`, `typeText`, `setValue`, `pressKey`, `scroll`, `secondaryAction`, `drag`, `actions`, plus `log`, `sleep`, `help()`; `return <value>` returns JSON).
   - Single-step actions (`click`, `type_text`, `set_value`, `press_key`, `scroll`, `perform_secondary_action`, `drag`) also take `args.snapshot_id` and return a fresh `snapshot_id` plus compact `<app_state_diff>` (use it directly; do NOT call `get_app_state` again after every action).
   - Element actions skip screenshots by default for speed (auto-captured on sparse/canvas trees and coordinate actions). Pass `screenshot: true` only when you need visual inspection, or `full: true` to force a full tree dump.
5. If any call or script fails with `user_took_control` (the user took control in Comma or paused/brought windows back from the macOS Notch), stop calling Computer Use actions immediately, tell the user you paused for them, and wait until they return control before calling `get_app_state` to refresh state and continue.
6. Call `action="end"` when the task is done.

If no environment has `computer_use_tool`, tell the user to open the Comma app on their Mac or Windows computer. On a Mac, they also allow Computer use. Do not do the task another way without asking.
