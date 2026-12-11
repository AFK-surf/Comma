# macOS file applications

In-process Node-API adapter over AppKit `NSWorkspace` association lookup and open (Electron `shell.openPath` cannot list or choose installations). It never searches Applications directories, runs a shell, changes default associations, or uses a helper.

`listApplicationsForFileName` resolves the extension through `UTType` off the JS thread and returns system-ordered applications with a default marker and optional PNG icons (`null` when unavailable). Values stay in Main: `DownloadsService` exposes opaque process-local IDs, each the exact installation URL the OS returned (not a signing identity), and rechecks it against the OS handlers for the actual saved file before opening; any mismatch or failure returns unavailable and never opens a different app.
`copyFileToClipboard` writes an `NSURL` via `NSPasteboard.writeObjects`; `files.copyDownload` takes only a saved-download handle, never renderer paths or MIME keys. Video Copy saves the original to Downloads first; complete-file Copy is disabled on web and other desktops.

```sh
pnpm --dir clients --filter @comma/electron exec node --import tsx scripts/build-native.ts --file-applications-only
COMMA_NATIVE_FILE_APPLICATIONS_SMOKE=1 pnpm --dir clients exec vitest run apps/electron/test/native-file-applications.test.ts   # needs the login session's Launch Services
```
