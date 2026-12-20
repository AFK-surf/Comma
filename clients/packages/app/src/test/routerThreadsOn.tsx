import {
  defaultCommaClientSettings,
  type CommaClientSettings,
} from "@comma/native-bridge";
import type { ReactNode } from "react";
import { StaticCommaClientSettingsProvider } from "../components/commaClientSettings";

/** The reader's settings with Router threads turned on (a Debug setting, off by default). */
export const routerThreadsOnSettings: CommaClientSettings = {
  ...defaultCommaClientSettings,
  routerThreadsEnabled: true,
};

/** Router threads on, for a test of what they show: the rest of the settings at their defaults. */
export function RouterThreadsOn({
  children,
  settings,
}: {
  children: ReactNode;
  settings?: Partial<CommaClientSettings> | undefined;
}) {
  return (
    <StaticCommaClientSettingsProvider
      settings={{ ...routerThreadsOnSettings, ...settings }}
    >
      {children}
    </StaticCommaClientSettingsProvider>
  );
}
