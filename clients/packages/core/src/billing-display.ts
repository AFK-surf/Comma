// How a person reads a credit amount. Stored and API amounts stay raw micro-credits (US$1 = 1,000,000 raw); a person
// reads display credits (US$1 = 1,000 display credits). Every client words a balance, a grant or a plan this way:
// nothing or less → "0", above nothing but below one display credit → "<1", else the whole display credits, rounded
// down, in full with the locale's grouping ("80,000", never "80K"). Add raw amounts before converting a total.

/** Raw micro-credits per display credit. */
export const DISPLAY_CREDITS_DIVISOR = 1_000;

/** A raw micro-credit amount as the display credits a person reads. */
export function formatDisplayCredits(rawCredits: number, locale?: string): string {
  if (!Number.isFinite(rawCredits) || rawCredits <= 0) return "0";
  if (rawCredits < DISPLAY_CREDITS_DIVISOR) return "<1";
  return new Intl.NumberFormat(locale, {
    maximumFractionDigits: 0,
    useGrouping: "always",
  }).format(Math.floor(rawCredits / DISPLAY_CREDITS_DIVISOR));
}
