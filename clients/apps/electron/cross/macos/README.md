# macOS build on Linux

Builds the macOS desktop app (Velopack package and `.dmg`) on Linux in Docker with the Linux Swift toolchain, LLVM `lld`, and the Command Line Tools macOS SDK. Needs Docker and `OPENDROPKIT_RELEASE_TOKEN`.

```sh
docker build -t comma-macos-cross clients/apps/electron/cross/macos
docker run --rm -v "$PWD:/src" -v comma-macos-cache:/cache -e OPENDROPKIT_RELEASE_TOKEN comma-macos-cross   # from the repository root; "shell" opens a shell
```

Output: `clients/apps/electron/Releases/<channel>/` (`.nupkg`, portable `.zip`, feed files, DMG; a delta when the previous release is present). Keep the `/cache` volume (downloads and the shared Swift SDK module cache). In a Git worktree also mount the main repository's `.git` at the same path.

## macOS SDK

`prepare-sdk.sh` downloads `CLTools_macOSNMOS_SDK.pkg` from `swcdn.apple.com`, checks its pinned SHA-256, and extracts it. To change the SDK: find "Command Line Tools for Xcode" in the current software update catalog, download its `CLTools_macOSNMOS_SDK.pkg` on a Mac and confirm `pkgutil --check-signature` names Apple, set `sdk_name`, `pkg_url`, `pkg_sha256` in `prepare-sdk.sh`, and set `SWIFT_VERSION` in the `Dockerfile` to the SDK `.swiftinterface` `swift-compiler-version`.

## Configuration

| Variable                                                | Default                     | Use                                                                                                                                                            |
| ------------------------------------------------------- | --------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `COMMA_TARGET_ARCH`                                     | `arm64`                     | Target architecture (`arm64` or `x64`).                                                                                                                        |
| `COMMA_BUILD_FLAVOR`                                    | `staging`                   | Release configuration.                                                                                                                                         |
| `COMMA_PACK_VERSION`                                    | `version` in `package.json` | Release version.                                                                                                                                               |
| `COMMA_MACOS_P12_FILE`, `COMMA_MACOS_P12_PASSWORD_FILE` | not set                     | Developer ID Application certificate (`.p12`) and its password. Without them, the build signs ad hoc.                                                          |
| `COMMA_MACOS_NOTARY_KEY_FILE`                           | not set                     | App Store Connect API key, as JSON from `rcodesign encode-app-store-connect-api-key`. With a certificate, the build notarizes and staples the app and the DMG. |

| Argument        | Default                   | Use                                                                                                             |
| --------------- | ------------------------- | --------------------------------------------------------------------------------------------------------------- |
| `UBUNTU_MIRROR` | not set                   | HTTPS apt mirror for the image's architecture, for example `https://mirrors.tuna.tsinghua.edu.cn/ubuntu-ports`. |
| `NODE_DIST`     | `https://nodejs.org/dist` | Node.js download mirror with the same layout.                                                                   |

## Limits

- With a certificate, `sign.sh` signs with the hardened runtime, a time stamp, and `build/entitlements.mac.entitlements` (as `scripts/sign-macos-app.ts`); `rcodesign` reads only legacy-encrypted `.p12` (`openssl pkcs12 -export -legacy`).
- `velopack/` runs `vpk`'s macOS packaging on Linux; the DMG uses UDBZ (Mac builds use ULMO).
- `bin/` stubs `xcrun`, `codesign`, `sips`, `iconutil`, `PlistBuddy`, `swift build` only for the options the scripts use. `macros/` supports `@State`, `#Preview`, `@Previewable`; other SwiftUI macros (`@Entry`, `@Animatable`) are unavailable.
- Back-deployment libraries are empty: native parts need macOS 13+ and use no parameter packs.
