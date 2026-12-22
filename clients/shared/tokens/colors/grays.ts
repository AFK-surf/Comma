/**
 * Gray palettes — Comma Design System.
 * `grayLightMode` / `grayDarkMode` are the default UI grays;
 * the remaining families are alternative tints.
 * Source: Figma "Colors" page (node 1023:36350).
 */
export const grayLightMode = {
  25: "#fdfdfd",
  50: "#fafafa",
  100: "#f5f5f5",
  200: "#f1f1f1",
  300: "#dfe0e2",
  400: "#b6b8bb",
  500: "#7f8286",
  600: "#5b5e63",
  700: "#4a4c50",
  800: "#222326",
  900: "#1a1b1e",
  950: "#111213",
} as const;

/**
 * 650, 750 and 850 are Comma's own half steps between the Figma steps: a dark floating surface
 * stands one half step above the page surface it opens over (see `semantic-dark.ts`).
 */
export const grayDarkMode = {
  25: "#fafafa",
  50: "#f6f6f6",
  100: "#f1f1f1",
  200: "#ededed",
  300: "#d1d1d1",
  400: "#a4a5a9",
  500: "#7e8187",
  600: "#54565a",
  650: "#3a3b3f",
  700: "#343538",
  750: "#2d2e31",
  800: "#27282b",
  850: "#1d1e20",
  900: "#18191b",
  950: "#0f0f10",
} as const;

export const grayBlue = {
  25: "#fcfcfd",
  50: "#f8f9fc",
  100: "#eaecf5",
  200: "#d5d9eb",
  300: "#b3b8db",
  400: "#717bbc",
  500: "#4e5ba6",
  600: "#3e4784",
  700: "#363f72",
  800: "#293056",
  900: "#101323",
  950: "#0d0f1c",
} as const;

export const grayCool = {
  25: "#fcfcfd",
  50: "#f9f9fb",
  100: "#eff1f5",
  200: "#dcdfea",
  300: "#b9c0d4",
  400: "#7d89b0",
  500: "#5d6b98",
  600: "#4a5578",
  700: "#404968",
  800: "#30374f",
  900: "#111322",
  950: "#0e101b",
} as const;

export const grayModern = {
  25: "#fcfcfd",
  50: "#f8fafc",
  100: "#eef2f6",
  200: "#e3e8ef",
  300: "#cdd5df",
  400: "#9aa4b2",
  500: "#697586",
  600: "#4b5565",
  700: "#364152",
  800: "#202939",
  900: "#121926",
  950: "#0d121c",
} as const;

export const grayNeutral = {
  25: "#fcfcfd",
  50: "#f9fafb",
  100: "#f3f4f6",
  200: "#e5e7eb",
  300: "#d2d6db",
  400: "#9da4ae",
  500: "#6c737f",
  600: "#4d5761",
  700: "#384250",
  800: "#1f2a37",
  900: "#111927",
  950: "#0d121c",
} as const;

export const grayIron = {
  25: "#fcfcfc",
  50: "#fafafa",
  100: "#f4f4f5",
  200: "#e4e4e7",
  300: "#d1d1d6",
  400: "#a0a0ab",
  500: "#70707b",
  600: "#51525c",
  700: "#3f3f46",
  800: "#26272b",
  900: "#1a1a1e",
  950: "#131316",
} as const;

export const grayTrue = {
  25: "#fcfcfc",
  50: "#fafafa",
  100: "#f5f5f5",
  200: "#e5e5e5",
  300: "#d6d6d6",
  400: "#a3a3a3",
  500: "#737373",
  600: "#525252",
  700: "#424242",
  800: "#292929",
  900: "#141414",
  950: "#0f0f0f",
} as const;

export const grayWarm = {
  25: "#fdfdfc",
  50: "#fafaf9",
  100: "#f5f5f4",
  200: "#e7e5e4",
  300: "#d7d3d0",
  400: "#a9a29d",
  500: "#79716b",
  600: "#57534e",
  700: "#44403c",
  800: "#292524",
  900: "#1c1917",
  950: "#171412",
} as const;
