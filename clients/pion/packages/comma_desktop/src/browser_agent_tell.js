// How the agent's page side says its words (browser_agent.pion), under the tab's nonce. The object said is the page's in
// nothing: with no prototype and only fields of its own, a setter or a `toJSON` the page put on `Object.prototype` is
// never called with it, and the nonce never read there.
(say, stringify, nonce, doc) => (words) => {
  try {
    say(stringify({ __proto__: null, commaAgent: 1, nonce, doc, ...words }));
  } catch {}
}
