/** A device's id in a few characters, beside its name where another device has the same name. */
export function deviceShortId(id: string): string {
  return `ID ${id.replace(/^[a-z]+_/, "").slice(-4)}`;
}
