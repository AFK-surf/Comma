import type {
  VoiceIntegration,
  VoiceKey,
  VoicePreferences,
  VoiceValue,
} from "@comma/core/contract";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { cleanup, render, screen, waitFor, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { beforeEach, expect, it, vi } from "vitest";
import { useVoiceSettingsCategory } from "../components/voice/useVoiceSettingsCategory";
import { SettingsCategory } from "./settingsHarness";

// Settings › System › Voice over a scripted core: a caller number is listed
// only once its SMS code checks out, its PIN is write-only, and a voice agent
// API key's plaintext is shown once, right after creation. The requests the
// core makes for each call are tested in packages/core/test/voice.test.ts.

const workspace = "wsp_voice";
const line = "+15550001111";
const caller = "+15551234567";
const secret = "salix_vk_e2eSecretValueThatIsShownOnce";
const readinessUrl = "https://salix.example.test/v1/agent-groups/grp_voice/voice";
const sessionsUrl = "wss://salix.example.test/v1/agent-groups/grp_voice/voice/sessions";

type CallerNumber = VoiceIntegration["numbers"][number];
const verified = (pin_set = false): CallerNumber => ({
  e164: caller,
  line,
  carrier: "twilio",
  pin_set,
  pin_locked_until: null,
  verified_at: 1_700_000_000_000,
  status: "verified",
});
const frontDesk: VoiceKey = {
  key_id: "gak_voice",
  name: "Front desk",
  prefix: secret.slice(0, 15),
  status: "active",
  created_at: 1_700_000_000,
  sessions_url: sessionsUrl,
  readiness_url: readinessUrl,
};

/**
 * Settings › Voice over a core holding `numbers` and `keys`. Each call is
 * noted; a code other than 246810 is refused as the server refuses it.
 */
async function openVoice(state: {
  numbers: CallerNumber[];
  keys: VoiceKey[];
  preferences?: VoicePreferences;
  voices?: string[];
}) {
  let customVoices = 0;
  let preferences: VoicePreferences = state.preferences ?? {
    voice: null,
    custom_voice: null,
    router_calls: false,
  };
  const made: [string, Record<string, unknown>][] = [];
  const core = createScriptedCore({
    values: (topic): VoiceValue | undefined =>
      topic.topic === "voice"
        ? {
            workspace,
            integration: {
              lines: [line],
              numbers: state.numbers,
              readiness: { ready: true, reason: null },
              sessions_url: sessionsUrl,
              readiness_url: readinessUrl,
              preferences,
              voices: state.voices ?? ["quartz", "gleam"],
            },
            keys: state.keys,
            integrationError: false,
            keysError: false,
          }
        : undefined,
    calls: (name, raw) => {
      const params = raw as Record<string, unknown>;
      made.push([name, params]);
      const answered = answer(name, params);
      core.changed("voice");
      return answered;
    },
  });
  const answer = (name: string, params: Record<string, unknown>) => {
    switch (name) {
      case "voice.checkCode":
        if (params.code !== "246810")
          throw Object.assign(new Error("invalid_code"), {
            code: "invalid_code",
            status: 422,
          });
        state.numbers = [verified()];
        return null;
      case "voice.setPin":
        state.numbers = [verified(params.pin !== "")];
        return null;
      case "voice.createKey":
        state.keys = [{ ...frontDesk, name: params.name as string }];
        return { ...state.keys[0], key: secret, sessions_url: sessionsUrl };
      case "voice.updateKey":
        state.keys = state.keys.map((key) =>
          key.key_id === params.key ? { ...key, ...(params as Partial<VoiceKey>) } : key
        );
        return null;
      case "voice.deleteKey":
        state.keys = state.keys.filter((key) => key.key_id !== params.key);
        return null;
      case "voice.setPreferences":
        preferences = {
          ...preferences,
          ...(params.routerCalls === undefined
            ? {}
            : { router_calls: params.routerCalls as boolean }),
        };
        return null;
      case "voice.preview":
        return { contentType: "audio/wav", audio: "UklGRg==" };
      case "voice.createCustomVoice":
        customVoices += 1;
        preferences = {
          ...preferences,
          voice: { kind: "custom" },
          custom_voice: {
            name: "",
            description: params.description as string,
            sample_key: `voice-${customVoices}`,
          },
        };
        return null;
      default:
        return null;
    }
  };
  const user = userEvent.setup();
  render(core.wrap(<VoicePage />));
  await waitFor(() =>
    expect(setting("voice.readiness.status")).toHaveTextContent("Ready")
  );
  return {
    user,
    /** The params of each call to `name`, in order. */
    called: (name: string) => made.filter(([n]) => n === name).map(([, p]) => p),
  };
}

function VoicePage() {
  return <SettingsCategory category={useVoiceSettingsCategory(true)} />;
}

const setting = (id: string) =>
  document.querySelector<HTMLElement>(`[data-setting-id="${id}"]`);
const numberRow = () => setting(`voice.number.${caller}.${line}`)!;
const keyRow = () => setting("voice.key.gak_voice")!;

beforeEach(() => {
  installNativeBridgeMock({ platform: "web" });
});

it("lists a caller number only once its SMS code checks out", async () => {
  const t = await openVoice({ numbers: [], keys: [] });
  const lineRow = setting(`voice.line.${line}`)!;
  expect(lineRow).toHaveTextContent(`Call ${line}`);
  await t.user.click(within(lineRow).getByRole("button", { name: "Add number" }));
  const add = within(await screen.findByRole("dialog", { name: "Add a phone number" }));
  expect(add.getByRole("button", { name: "Send code" })).toBeDisabled();
  await t.user.click(add.getByRole("textbox", { name: "Phone number" }));
  await t.user.paste(caller);
  await t.user.click(add.getByRole("button", { name: "Send code" }));

  const code = within(await screen.findByRole("dialog", { name: "Enter the code" }));
  const field = () => code.getByRole("textbox", { name: "Code" });
  await t.user.click(field());
  await t.user.paste("111111");
  await t.user.click(code.getByRole("button", { name: "Verify" }));
  expect(
    await code.findByText(/The code is not correct or has expired\./)
  ).toBeInTheDocument();
  expect(numberRow()).toBeNull();
  await t.user.clear(field());
  await t.user.paste("246810");
  await t.user.click(code.getByRole("button", { name: "Verify" }));
  await waitFor(() =>
    expect(screen.queryByRole("dialog", { name: "Enter the code" })).toBeNull()
  );
  expect(numberRow()).toHaveTextContent("Verified");
  expect(numberRow()).toHaveTextContent("No PIN");
  expect(t.called("voice.startVerification")).toEqual([
    { workspace, e164: caller, line },
  ]);
  expect(t.called("voice.checkCode")).toEqual([
    { workspace, e164: caller, code: "111111", line },
    { workspace, e164: caller, code: "246810", line },
  ]);
});

it("sets a caller's PIN, and shows only that one is set", async () => {
  const t = await openVoice({ numbers: [verified()], keys: [] });
  await t.user.click(
    within(numberRow()).getByRole("button", { name: "Number actions" })
  );
  await t.user.click(await screen.findByRole("menuitem", { name: "Set PIN" }));
  const pin = await screen.findByRole("dialog", { name: "Caller PIN" });
  await t.user.click(pin.querySelector("input")!);
  await t.user.paste("2468");
  await t.user.click(within(pin).getByRole("button", { name: "Save PIN" }));
  await waitFor(() =>
    expect(screen.queryByRole("dialog", { name: "Caller PIN" })).toBeNull()
  );
  expect(numberRow()).toHaveTextContent("PIN set");
  expect(numberRow()).not.toHaveTextContent("2468");
  expect(t.called("voice.setPin")).toEqual([{ workspace, e164: caller, pin: "2468" }]);
});

it("shows a new voice key's plaintext and a comma-voice command once", async () => {
  const t = await openVoice({ numbers: [], keys: [] });
  await t.user.click(screen.getByRole("button", { name: "New voice key" }));
  const create = within(await screen.findByRole("dialog", { name: "New voice key" }));
  await t.user.click(create.getByRole("textbox", { name: "Name" }));
  await t.user.paste("Front desk");
  await t.user.click(create.getByRole("button", { name: "Create key" }));
  const created = await screen.findByTestId("voice-key-created");
  expect(screen.getByTestId("voice-key-secret")).toHaveTextContent(secret);
  const example = screen.getByTestId("voice-key-example");
  expect(example).toHaveTextContent(
    "export COMMA_VOICE_SERVER='https://salix.example.test'"
  );
  expect(example).toHaveTextContent("export COMMA_VOICE_GROUP='grp_voice'");
  // The key goes to an owner-only file and reaches the CLI by --key-file,
  // never through the environment.
  expect(example).toHaveTextContent(
    `(umask 077; printf '%s' '${secret}' > ~/.comma-voice-key)`
  );
  expect(example).toHaveTextContent(
    "comma-voice check --key-file ~/.comma-voice-key && comma-voice call --key-file ~/.comma-voice-key"
  );
  expect(example).not.toHaveTextContent("COMMA_VOICE_API_KEY");
  expect(t.called("voice.createKey")).toEqual([{ workspace, name: "Front desk" }]);

  await t.user.click(within(created).getByRole("button", { name: "Done" }));
  expect(screen.queryByTestId("voice-key-created")).toBeNull();
  expect(screen.queryByText(secret)).toBeNull();
  expect(keyRow()).toHaveTextContent("Front desk");
  expect(keyRow()).toHaveTextContent("Active");
});

it("copies the new key and its command through the desktop app's clipboard", async () => {
  // Electron denies the renderer's own clipboard; Main writes it.
  const writeText = vi.fn(async () => ({ ok: true as const }));
  installNativeBridgeMock({ platform: "electron", clipboard: { writeText } });
  const t = await openVoice({ numbers: [], keys: [] });
  await t.user.click(screen.getByRole("button", { name: "New voice key" }));
  const create = within(await screen.findByRole("dialog", { name: "New voice key" }));
  await t.user.click(create.getByRole("textbox", { name: "Name" }));
  await t.user.paste("Front desk");
  await t.user.click(create.getByRole("button", { name: "Create key" }));
  const created = within(await screen.findByTestId("voice-key-created"));

  await t.user.click(created.getByRole("button", { name: "Copy" }));
  expect(writeText).toHaveBeenLastCalledWith({ text: secret });
  expect(await created.findByRole("button", { name: "Copied" })).toBeInTheDocument();

  await t.user.click(created.getByRole("button", { name: "Copy command" }));
  expect(writeText).toHaveBeenLastCalledWith({
    text: screen.getByTestId("voice-key-example").textContent,
  });
  expect(writeText).toHaveBeenCalledTimes(2);
});

it("disables a voice key, then deletes it once confirmed", async () => {
  const t = await openVoice({ numbers: [], keys: [frontDesk] });
  await t.user.click(within(keyRow()).getByRole("button", { name: "Key actions" }));
  await t.user.click(await screen.findByRole("menuitem", { name: "Disable key" }));
  await waitFor(() => expect(keyRow()).toHaveTextContent("Disabled"));
  expect(t.called("voice.updateKey")).toEqual([
    { workspace, key: "gak_voice", status: "disabled" },
  ]);

  await t.user.click(within(keyRow()).getByRole("button", { name: "Key actions" }));
  await t.user.click(await screen.findByRole("menuitem", { name: "Delete key" }));
  await t.user.click(
    within(
      await screen.findByRole("dialog", { name: "Delete this voice agent API key?" })
    ).getByRole("button", { name: "Delete key" })
  );
  await waitFor(() => expect(setting("voice.key.gak_voice")).toBeNull());
  expect(t.called("voice.deleteKey")).toEqual([{ workspace, key: "gak_voice" }]);
});

it("shows the calls with the Router first, above the phone line and the API keys", async () => {
  await openVoice({ numbers: [], keys: [] });
  const order = [
    "voice.calls.voice",
    "voice.calls.router",
    `voice.line.${line}`,
    "voice.keys.new",
  ].map((id) => setting(id));
  expect(order.every(Boolean)).toBe(true);
  for (let i = 1; i < order.length; i++)
    expect(
      order[i - 1]!.compareDocumentPosition(order[i]!) &
        Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();
});

it("calls the Router and makes a custom voice", async () => {
  const t = await openVoice({ numbers: [], keys: [] });
  const router = setting("voice.calls.router")!;
  expect(router).toHaveTextContent("Call Router");
  await t.user.click(within(router).getByRole("switch"));
  await waitFor(() =>
    expect(t.called("voice.setPreferences")).toEqual([{ workspace, routerCalls: true }])
  );

  await t.user.click(
    within(setting("voice.calls.custom")!).getByRole("button", { name: "Create" })
  );
  const dialog = within(
    await screen.findByRole("dialog", { name: "Create a custom voice" })
  );
  await t.user.click(dialog.getByRole("textbox", { name: "Description" }));
  await t.user.paste("A warm voice speaking Mandarin.");
  await t.user.click(dialog.getByRole("button", { name: "Create" }));
  await waitFor(() =>
    expect(screen.queryByRole("dialog", { name: "Create a custom voice" })).toBeNull()
  );
  expect(t.called("voice.createCustomVoice")).toEqual([
    { workspace, description: "A warm voice speaking Mandarin." },
  ]);
  expect(setting("voice.calls.custom")).toHaveTextContent(
    "A warm voice speaking Mandarin."
  );
});

it("plays a sample of the chosen voice, stops it, and plays it again without asking twice", async () => {
  const play = vi
    .spyOn(window.HTMLMediaElement.prototype, "play")
    .mockResolvedValue(undefined);
  const pause = vi
    .spyOn(window.HTMLMediaElement.prototype, "pause")
    .mockReturnValue(undefined);
  const t = await openVoice({
    numbers: [],
    keys: [],
    preferences: {
      voice: { kind: "preset", name: "gleam" },
      custom_voice: null,
      router_calls: false,
    },
  });
  const row = () => within(setting("voice.calls.preview")!);

  await t.user.click(row().getByRole("button", { name: "Play" }));
  await t.user.click(await row().findByRole("button", { name: "Stop" }));
  expect(t.called("voice.preview")).toEqual([
    { workspace, voice: { kind: "preset", name: "gleam" }, language: "en" },
  ]);
  expect(play).toHaveBeenCalledTimes(1);
  expect(pause).toHaveBeenCalled();

  await t.user.click(await row().findByRole("button", { name: "Play" }));
  await row().findByRole("button", { name: "Stop" });
  expect(play).toHaveBeenCalledTimes(2);
  expect(t.called("voice.preview")).toHaveLength(1);
});

it("asks for a sample of a custom voice made again, a new voice even from the same description", async () => {
  vi.spyOn(window.HTMLMediaElement.prototype, "play").mockResolvedValue(undefined);
  vi.spyOn(window.HTMLMediaElement.prototype, "pause").mockReturnValue(undefined);
  const t = await openVoice({ numbers: [], keys: [] });
  const row = () => within(setting("voice.calls.preview")!);
  const makeVoice = async (button: string) => {
    await t.user.click(
      within(setting("voice.calls.custom")!).getByRole("button", { name: button })
    );
    const dialog = within(
      await screen.findByRole("dialog", { name: "Create a custom voice" })
    );
    await t.user.click(dialog.getByRole("textbox", { name: "Description" }));
    await t.user.paste("A warm voice speaking Mandarin.");
    await t.user.click(dialog.getByRole("button", { name: "Create" }));
    await waitFor(() =>
      expect(screen.queryByRole("dialog", { name: "Create a custom voice" })).toBeNull()
    );
  };
  const sample = async () => {
    await t.user.click(await row().findByRole("button", { name: "Play" }));
    await t.user.click(await row().findByRole("button", { name: "Stop" }));
  };

  await makeVoice("Create");
  await sample();
  await sample();
  expect(t.called("voice.preview")).toEqual([
    { workspace, voice: { kind: "custom" }, language: "en" },
  ]);

  await makeVoice("Make again");
  await sample();
  expect(t.called("voice.preview")).toHaveLength(2);
});

it("keeps each voice's sample on the device and plays it on the next visit without asking", async () => {
  vi.spyOn(window.HTMLMediaElement.prototype, "play").mockResolvedValue(undefined);
  vi.spyOn(window.HTMLMediaElement.prototype, "pause").mockReturnValue(undefined);
  const kept = new Map<string, Blob>();
  vi.stubGlobal("caches", {
    open: async () => ({
      match: async (url: string) => {
        const blob = kept.get(url);
        return blob ? { blob: async () => blob } : undefined;
      },
      put: async (url: string, response: Response) => {
        kept.set(url, await response.blob());
      },
    }),
  });
  const visit = async (name: string) => {
    const t = await openVoice({
      numbers: [],
      keys: [],
      preferences: {
        voice: { kind: "preset", name },
        custom_voice: null,
        router_calls: false,
      },
    });
    const row = within(setting("voice.calls.preview")!);
    await t.user.click(row.getByRole("button", { name: "Play" }));
    await t.user.click(await row.findByRole("button", { name: "Stop" }));
    return t.called("voice.preview").length;
  };

  try {
    expect(await visit("gleam")).toBe(1);
    expect(kept.size).toBe(1);
    cleanup();
    // The next visit plays it from the device; another voice is kept apart.
    expect(await visit("gleam")).toBe(0);
    cleanup();
    expect(await visit("harema")).toBe(1);
    expect(kept.size).toBe(2);
  } finally {
    vi.unstubAllGlobals();
  }
});

it("shows localized subtitles and accented labels for added GPT-Live-1.2 preset voices", async () => {
  const t = await openVoice({
    numbers: [],
    keys: [],
    voices: ["bailin", "tanyang", "compas", "luciernaga", "yomna"],
  });
  await t.user.click(within(setting("voice.calls.voice")!).getByRole("button"));
  const list = within(await screen.findByRole("listbox"));
  expect(list.getByRole("option", { name: /Bailin/ })).toHaveTextContent(
    "Chinese · female"
  );
  expect(list.getByRole("option", { name: /Tanyang/ })).toHaveTextContent(
    "Chinese · male"
  );
  expect(list.getByRole("option", { name: /Compás/ })).toBeInTheDocument();
  expect(list.getByRole("option", { name: /Luciérnaga/ })).toBeInTheDocument();
  expect(list.getByRole("option", { name: /Yomna/ })).toBeInTheDocument();
});
