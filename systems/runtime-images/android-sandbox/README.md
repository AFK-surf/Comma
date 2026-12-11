# Android sandbox image

Layers on an existing `comma-coding-sandbox:amd64` image; publish and deploy only through the mainline release flow.

```sh
systems/runtime-images/android-sandbox/build.sh /tmp/android-sandbox-image [other-local-coding-image]
```

Command-line tools are fixed at `15859902`; `sdkmanager` resolves stable Emulator, platform-tools, and API 30 Google APIs x86_64 at build time (recorded in the build log). Create each sandbox (`android-nothing`, `android-n2`) as a keep sandbox: login `comma`, 2 vCPUs, 8 GiB RAM, 32 GiB disk, `semi_persistent=true`, `keep=true`, on nodes with working guest KVM (confirm KVM and a real Emulator run at deployment). After `sbx-firstboot`:

```sh
sudo -u comma -H comma-android-init
sudo -u comma -H comma-android-station enroll https://YOUR-COMMA-SERVER ONE_TIME_TOKEN --provider comma
```

The image holds no enrollment token or Device state (`/home/comma/.comma/android-station`, `/home/comma/.android`). Station screen controls start and close `api30-phone` (2 GiB, SwiftShader); it survives Station restarts and ends with the guest.
