// Chinese puts a space between Han characters and Latin words or numbers ("在 Lin’s MacBook Pro
// 上运行") and none between Han characters ("在陈琳的 MacBook Pro 上运行"). A message whose values
// can be written in either script (a person's or a device's name) leaves the spaces around its
// values out, and is set in with `spacedMessage`.

// Two private-use characters mark a value's edges while the message is set in; no message or name holds them.
const valueStart = "\uE000";
const valueEnd = "\uE001";
/** A value's edge where a Han character meets a Latin letter or a digit, either way round. */
const scriptEdge =
  /(\p{Script=Han})[\uE000\uE001](?=[\p{Script=Latin}0-9])|([\p{Script=Latin}0-9])[\uE000\uE001](?=\p{Script=Han})/gu;
const valueEdges = /[\uE000\uE001]/gu;

/**
 * `message` with `values` set in: where a value meets the message's own text, a Han character
 * and a Latin letter or digit get one space between them. Everything else stays as written,
 * the inside of a value too.
 */
export function spacedMessage<Values extends Record<string, unknown>>(
  message: (values: Values) => string,
  values: Values
): string {
  const marked = Object.fromEntries(
    Object.entries(values).map(([name, value]) => [
      name,
      `${valueStart}${String(value)}${valueEnd}`,
    ])
  ) as Values;
  return message(marked)
    .replace(scriptEdge, (_edge, han?: string, latin?: string) => `${han ?? latin} `)
    .replace(valueEdges, "");
}
