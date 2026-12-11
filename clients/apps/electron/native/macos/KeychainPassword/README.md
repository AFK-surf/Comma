# Keychain password

macOS-only Node-API addon that reads one generic keychain item for Settings > Browser sign-in import (e.g. `Chrome Safe Storage`). It calls `SecItemCopyMatching` on a GCD queue so the macOS prompt names Comma. **Never use the `security` CLI for this**: its prompt names `security`, and "Always Allow" would let every process running `security` read the key. The addon writes nothing and starts no process.

```ts
const addon = loadKeychainPasswordAddon({ isPackaged: app.isPackaged, logger });
await addon.readGenericPassword("Chrome Safe Storage", "Chrome");
// { status: "found", password } | { status: "missing" | "denied" | "failed" }  (failed elsewhere or unbuilt)
```

```sh
pnpm --dir clients --filter @comma/electron exec node --import tsx scripts/build-native.ts --keychain-password-only
```
