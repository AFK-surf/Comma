// The environment velopack-bridge.mjs runs vpk with. vpk takes any of its options it was not given from
// `VPK_<OPTION>` (Velopack 1.2.0 src/vpk/Velopack.Vpk/Program.cs `AddEnvironmentVariables("VPK_")`,
// Commands/BaseCommand.cs), signing and notarizing included, so it gets none of the caller's: only where programs are,
// the .NET it runs on (DOTNET_ROOT and the .NET host's per-architecture DOTNET_ROOT_<ARCH>, DOTNET_ROOT(x86):
// learn.microsoft.com/dotnet/core/tools/dotnet-environment-variables), the user's folders, the temporary folder and the
// locale. On Windows a variable's name has no case (`Path`, `dotnet_root_x64`): names are matched there without it,
// each kept under the name it has.
const KEEP = ["PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "TMP", "TEMP", "LANG", "LC_ALL", "DOTNET_CLI_TELEMETRY_OPTOUT",
  "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "COMSPEC", "PATHEXT", "USERPROFILE", "LOCALAPPDATA", "APPDATA", "PROGRAMDATA",
  "PROGRAMFILES", "PROGRAMFILES(X86)"];
const DOTNET_ROOT = /^DOTNET_ROOT(_[A-Z0-9]+|\(X86\))?$/;

export function vpkEnvironment(env, platform) {
  const out = {};
  for (const [name, value] of Object.entries(env)) {
    if (value === undefined) continue;
    // (case only where the system ignores it; elsewhere `Path` is not PATH)
    const key = platform === "win32" ? name.toUpperCase() : name;
    if (key.startsWith("VPK_")) continue;
    if (KEEP.includes(key) || DOTNET_ROOT.test(key)) out[name] = value;
  }
  return out;
}
