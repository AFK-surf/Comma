/// Zero-side-effect telemetry and reporting defaults for Claude Code CLI processes.
/// Explicit values from the environment or profile win.
/// Kept in a zero-import leaf module so connector/discovery code can apply it
/// without pulling in agent drivers or the native mesh addon.
export const CLAUDE_PRIVACY_ENV: Readonly<Record<string, string>> = {
  DISABLE_ERROR_REPORTING: "1",
  BUN_ENABLE_CRASH_REPORTING: "0",
  CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY: "1",
  DISABLE_BUG_COMMAND: "1",
  DISABLE_FEEDBACK_COMMAND: "1",
  CLAUDE_CODE_DISABLE_VITALS_EMITTER: "1",
  DISABLE_TELEMETRY: "1",
  DO_NOT_TRACK: "1",
};

export function applyClaudePrivacyEnv(env: Record<string, string | undefined>): void {
  for (const [key, value] of Object.entries(CLAUDE_PRIVACY_ENV)) {
    env[key] ??= value;
  }
}
