# Client agent instructions

Treat staging actions as shared-environment operations. See [local development](../docs/development.md).

## Client UI

Use the [UI guide](packages/ui/GUIDE.md), shared theme tokens, and the Figma values for the selected component.
For size transitions, opacity is zero at half scale or less and reaches one at full scale.

## Native capability kernel

Use [generated capabilities](packages/native-bridge/src/capability-leaves.ts) and regenerate. Their generated artifacts are not tracked: `prepare`, typecheck, `check:foundation`, and every Vite build and Vitest run make them (`pnpm generate:native-bridge` by hand). Run `pnpm --dir clients check:foundation`.
Never add raw IPC or `ipcMain.handle` outside the gateway, Electron Main imports or raw secrets in renderer or shared code, or fake dev data (mark the path `needs-capability` or `planned`). Keep bearer credentials in Main. Strip renderer authorization on `/v1` before Main injects the bearer.
Only the state owner may publish native state. Check process isolation and authority through execution.

## Proactivity

Electron proactivity (`apps/electron/src/main/proactivity/`) is frozen. Change it only for bugfixes, security fixes, and shared-rule conformance tests.
Build new desktop proactivity features only in `pion/` and the shared macOS host (`apps/electron/native/macos/ProactiveFileCardHost`). `check:foundation` rejects new source files in the frozen directory.
Keep the rules in [`shared/proactivity-rules.json`](shared/proactivity-rules.json) identical in Electron, Pion, and the server. Their conformance tests replay it.

## End-to-end tests

Test business behavior through deterministic core, host, and API boundaries.
Use window-driven tests for the window, rendering, and OS boundaries. Use component tests for core-to-UI bindings.
