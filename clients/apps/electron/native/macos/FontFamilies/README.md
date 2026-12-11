# Font families

macOS-only Node-API addon listing installed font families for Settings > Appearance > Font via `CTFontManagerCopyAvailableFontFamilyNames` on a libuv worker (not `queryLocalFonts`, which is slow and needs a permission). It starts no process and reads no font files. `await addon.familyNames()` returns names or `null` (other platforms or unbuilt; Appearance then shows only the default typeface).

```sh
pnpm --dir clients --filter @comma/electron exec node --import tsx scripts/build-native.ts --font-families-only
```
