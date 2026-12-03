// The station's extension inside Pi (`pi -e <this file>`, agents/pi.ts): registers a per-session provider (when given)
// and the station's HTTP MCP server ("comma", direct exposure -> mcp__comma__<tool>).
// Plain JavaScript that imports nothing: Pi loads it from the station's directory, where Pi's packages do not resolve.

export default function comma(pi) {
  const setup = JSON.parse(process.env.COMMA_PI_SETUP ?? "{}");
  if (setup.provider) pi.registerProvider("comma", setup.provider);
  if (setup.tools?.url) {
    pi.registerMcpServer("comma", {
      url: setup.tools.url,
      headers: { Authorization: `Bearer ${process.env.COMMA_STATION_MCP_TOKEN ?? ""}` },
      exposure: "direct",
      description: "Comma station: this chat and its station tools",
    });
  }
}
