/**
 * The macOS signing settings of a Velopack release.
 *
 * By default vpk notarizes the app, and the DMG is notarized again. With COMMA_MACOS_SINGLE_NOTARIZE=1 (staging) vpk
 * only signs, and the one notarization of the DMG also gives Apple's ticket for the app it holds.
 */
export interface MacReleaseSigning {
  identity: string;
  keychain: string;
  notaryProfile: string | undefined;
  singleNotarize: boolean;
}

export function macReleaseSigning(
  env: NodeJS.ProcessEnv,
  user: "vpk" | "dmg"
): MacReleaseSigning {
  const singleNotarize = env.COMMA_MACOS_SINGLE_NOTARIZE === "1";
  const identity = env.COMMA_MACOS_SIGN_IDENTITY;
  const keychain = env.COMMA_MACOS_KEYCHAIN;
  const notaryProfile = env.COMMA_MACOS_NOTARY_PROFILE;
  const needsProfile = user === "dmg" || !singleNotarize;
  if (!identity || !keychain || (needsProfile && !notaryProfile)) {
    throw new Error(
      `${user === "vpk" ? "COMMA_MACOS_SIGN=1" : "DMG creation"} requires COMMA_MACOS_SIGN_IDENTITY, ` +
        `COMMA_MACOS_KEYCHAIN${needsProfile ? ", and COMMA_MACOS_NOTARY_PROFILE" : ""}.`
    );
  }
  return { identity, keychain, notaryProfile, singleNotarize };
}

/** vpk's signing arguments: it notarizes the app only when the DMG's notarization does not cover it. */
export function velopackMacSignArgs(env: NodeJS.ProcessEnv, entitlements: string) {
  const { identity, keychain, notaryProfile, singleNotarize } = macReleaseSigning(
    env,
    "vpk"
  );
  return [
    "--signAppIdentity",
    identity,
    "--signEntitlements",
    entitlements,
    "--signDisableDeep",
    "true",
    // Comma distributes macOS first-install builds as DMGs, not Velopack PKGs.
    "--noInst",
    "true",
    "--keychain",
    keychain,
    ...(singleNotarize ? [] : ["--notaryProfile", notaryProfile!]),
  ];
}
