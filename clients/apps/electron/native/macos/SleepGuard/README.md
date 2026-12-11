# Sleep Guard

Keeps a Mac awake with the lid closed while Comma runs ("Keep awake with lid closed"). Power assertions cannot stop clamshell sleep; only the root-only `pmset -a disablesleep 1` flag can, and it is system-wide and persists. **Comma must never leave it set after it quits or crashes.**

## Parts

- `Sources/CommaSleepGuard`: a root daemon started by launchd on its Mach service (`<app bundle id>.sleep-guard`, plist written by `scripts/sleep-guard-launchd.ts`). It accepts only clients signed by its own team with Comma's bundle id (ad-hoc dev builds: bundle id only), holds the flag per XPC connection, clears it after the last holder leaves, and never clears a flag set before Comma set it.
- Recovery: per-flavor marker files in `/var/db/comma-sleep-guard`, all checks under `flock` on `/var/db/comma-sleep-guard.lock`; on start (`RunAtLoad`, so also after power loss) and SIGTERM the daemon removes its marker and clears the flag if no other marker remains. A marker is removed only after the flag is clear.
- `src/sleep_guard.mm`: Node-API addon that registers the daemon with `SMAppService` and holds the XPC connection while the setting is on.

## Approval

The user approves the daemon once in System Settings › General › Login Items (`keepAwakeWhenLidClosedStatus`, not persisted; `notFound`/`notRegistered` show as `not-registered`). Turning the setting on registers if needed and opens a dialog to Login Items; cancelling withdraws the choice. At launch Comma resumes only an approved daemon and never registers it or opens Settings. Turning the daemon off in Login Items restores sleep.

Build: `pnpm build:native` into `dist/native/macos`; `scripts/sign-macos-app.ts` signs the daemon with the app.
