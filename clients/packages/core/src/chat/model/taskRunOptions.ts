// The ways a Task can run from now on (`chatView.setTaskRun`), as a picker lists them: inside Comma with the
// workspace's default Task model or a catalog model some profile serves; on the workspace's Cloud VM (named as its
// Agent VMM Host's station there, not offered once retired elsewhere) or one of the person's computers that takes Tasks
// now, with its runtime's default or a model its profiles enabled; a sandbox Task on its own sandbox, with its
// runtime's default or a model its station runs.
import type { ChatTaskRun, ChatTaskRunChoice } from "@comma/chat-contract";
import type { DevicesValue, ModelsValue, ShownDevice } from "../../contract.ts";

export interface TaskRunOption {
  /** Unique among the options. */
  id: string;
  run: ChatTaskRunChoice;
  /**
   * Where it runs, as a Task's run names it: a computer with the name the person gave it. The Cloud VM is named so also
   * where `run` names it as its Agent VMM Host's station.
   */
  place: ChatTaskRun["place"];
  /** The model's name; absent for a default, which `runtime` names on a computer. */
  model?: string;
  runtime?: (typeof RUNTIMES)[number];
  /** The model's maker, whose mark the picker shows (`comma` for Comma's own). */
  vendor?: string;
}

const RUNTIMES = [
  "claude",
  "codex",
  "agy",
  "grok",
  "devin",
  "hermes",
  "kiro",
  "dsh",
  "pi",
  "cursor",
  "copilot",
] as const;
export const STATION_RUNTIME_NAMES: Record<(typeof RUNTIMES)[number], string> = {
  claude: "Claude Code",
  codex: "Codex",
  agy: "Antigravity CLI",
  grok: "Grok Build",
  devin: "Devin",
  hermes: "Hermes Agent",
  kiro: "Kiro",
  dsh: "DeepSeek Harness",
  pi: "Pi",
  cursor: "Cursor",
  copilot: "GitHub Copilot",
};

export const STATION_RUNTIME_VENDORS = {
  claude: "anthropic",
  codex: "openai",
  agy: "google",
  grok: "xai",
  devin: "cognition",
  hermes: "hermes",
  kiro: "kiro",
  dsh: "deepseek",
  pi: "pi",
  cursor: "cursor",
  copilot: "github-copilot",
} as const satisfies Record<(typeof RUNTIMES)[number], string>;

/** Normalizes a model spelling the same way `comma_profiles::model_key` does for catalog lookups. */
function normalizeModelKey(spelled: string): string {
  const id = spelled.trim().toLowerCase();
  const bracket = id.indexOf("[");
  const base = bracket >= 0 ? id.slice(0, bracket) : id;
  const context = bracket >= 0 ? id.slice(bracket) : "";
  const afterSlash = base.split("/").at(-1) ?? "";
  let model = afterSlash.split("@")[0] ?? "";
  while (true) {
    const dot = model.indexOf(".");
    if (dot <= 0 || dot === model.length - 1) break;
    const head = model.slice(0, dot);
    if (!/^[a-z]+$/.test(head)) break;
    model = model.slice(dot + 1);
  }
  const versionAt = model.lastIndexOf("-v");
  if (versionAt >= 0 && /^[0-9]+(?::[0-9]+)?$/.test(model.slice(versionAt + 2))) {
    model = model.slice(0, versionAt);
  }
  return `${model}${context}`;
}

/**
 * Reasoning efforts a station runtime model offers: as the station's check reported them (an empty list: none),
 * else the runtime's standard levels (matching `systems/station/src/sessions/pool.ts`).
 */
export function stationRunEfforts(
  runtime: string | undefined,
  model: string | null | undefined,
  catalog?: Readonly<Record<string, Readonly<Record<string, readonly string[]>>>> | null
): readonly string[] {
  if (!runtime) return [];
  const models = catalog?.[runtime];
  if (model !== null && model !== undefined && models) {
    const exact = models[model];
    if (exact) return exact;
    const key = normalizeModelKey(model);
    for (const [id, levels] of Object.entries(models)) {
      if (normalizeModelKey(id) === key) return levels;
    }
  }
  if (runtime === "agy" || runtime === "kiro" || runtime === "copilot")
    return ["low", "medium", "high"];
  if (runtime === "hermes" || runtime === "cursor") return [];
  if (runtime === "dsh") return ["low", "medium", "high", "max"];
  if (runtime === "pi") return ["minimal", "low", "medium", "high", "xhigh", "max"];
  return runtime === "codex"
    ? ["minimal", "low", "medium", "high", "xhigh"]
    : ["low", "medium", "high", "xhigh", "max"];
}

/** A computer takes a Task now: connected, and its station speaks the Tasks protocol. */
const takesTasks = (device: ShownDevice) =>
  device.status === "connected" &&
  (device.tasks_readiness === undefined || device.tasks_readiness === "ready");

/**
 * The options, Comma's first, then the Cloud VM's, then each computer's; none of a place that cannot take a Task. A
 * Task that cannot move (`within`, where it runs now: a station, the Cloud VM, or a sandbox Task's own sandbox) has
 * only that place's options, of each runtime (a sandbox's from the models its station runs, `taskModels`: none while it is not
 * connected); one that cannot run inside Comma (`computers`) only the computers'.
 */
export function taskRunOptions(
  models:
    | (Pick<ModelsValue, "models"> & Partial<Pick<ModelsValue, "agents">>)
    | null
    | undefined,
  devices: Pick<DevicesValue, "devices" | "cloud"> | null | undefined,
  limits: { within?: ChatTaskRun | undefined; computers?: boolean | undefined } = {}
): TaskRunOption[] {
  const { within, computers } = limits;
  if (within) {
    const place = within.place;
    if (place.kind === "station")
      return taskRunOptions(models, devices).filter(
        (option) =>
          option.run.runsOn.kind === "station" &&
          option.run.runsOn.deviceId === place.deviceId
      );
    // The server names a Task on the Group's own VM as on the Cloud VM, also where it runs on its Agent VMM Host.
    if (place.kind === "cloud_vm")
      return taskRunOptions(models, devices).filter(
        (option) => option.place.kind === "cloud_vm"
      );
    if (place.kind === "sandbox")
      return runtimeOptions(
        "sandbox",
        { kind: "sandbox" },
        place,
        { task_models: place.taskModels },
        true
      );
    return [];
  }
  if (computers)
    return taskRunOptions(models, devices).filter(
      (option) => option.place.kind === "station"
    );
  const salix = { kind: "salix" } as const;
  const options: TaskRunOption[] = [
    { id: "salix", run: { runsOn: salix, model: null }, place: salix, vendor: "comma" },
  ];
  for (const model of models?.models ?? [])
    if (model.serving.length > 0 && model.listed !== false)
      options.push({
        id: `salix:${model.id}`,
        run: { runsOn: salix, model: { kind: "catalog", model: model.id } },
        place: salix,
        model: model.name,
        vendor: model.vendor,
      });
  const cloud = devices?.cloud;
  const taskPlace = models?.agents?.task_place;
  // On an Agent VMM Host the Cloud VM is that Host's station, and a Task names it so; elsewhere it is named as the
  // Cloud VM, which is no place once retired.
  const cloudRunsOn: ChatTaskRunChoice["runsOn"] | null =
    cloud && taskPlace?.cloud_vm_station === cloud.device_id
      ? { kind: "station", deviceId: cloud.device_id }
      : taskPlace?.cloud_vm_retired
        ? null
        : { kind: "cloud_vm" };
  if (cloud && cloudRunsOn && takesTasks(cloud)) {
    const place = { kind: "cloud_vm" } as const;
    // Its default is Comma's own model, run with Codex.
    options.push({
      id: "cloud_vm",
      run: { runsOn: cloudRunsOn, model: null },
      place,
      vendor: "comma",
    });
    options.push(...runtimeOptions("cloud_vm", cloudRunsOn, place, cloud, false));
  }
  for (const device of devices?.devices ?? []) {
    if (!takesTasks(device)) continue;
    const runsOn = { kind: "station", deviceId: device.device_id } as const;
    const place = {
      kind: "station",
      deviceId: device.device_id,
      name: device.name,
    } as const;
    options.push(
      ...runtimeOptions(`station:${device.device_id}`, runsOn, place, device, true)
    );
  }
  return options;
}

/** A place's options by runtime: its default (where `defaults`), then each model its station runs. */
function runtimeOptions(
  key: string,
  runsOn: ChatTaskRunChoice["runsOn"],
  place: TaskRunOption["place"],
  device: Pick<ShownDevice, "task_models">,
  defaults: boolean
): TaskRunOption[] {
  const options: TaskRunOption[] = [];
  for (const runtime of RUNTIMES) {
    const models = device.task_models?.[runtime];
    // A runtime it reports no models for runs nothing a Task can name: no account for it there.
    if (!models || models.length === 0) continue;
    const vendor = STATION_RUNTIME_VENDORS[runtime];
    if (defaults)
      options.push({
        id: `${key}:${runtime}`,
        run: { runsOn, model: { kind: "runtime", provider: runtime } },
        place,
        runtime,
        vendor,
      });
    for (const model of models)
      options.push({
        id: `${key}:${runtime}:${model}`,
        run: { runsOn, model: { kind: "runtime", provider: runtime, model } },
        place,
        model,
        runtime,
        vendor,
      });
  }
  return options;
}
