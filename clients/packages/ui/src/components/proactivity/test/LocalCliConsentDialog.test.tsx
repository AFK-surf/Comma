import { CommaI18nProvider } from "@comma/i18n/react";
import { act, render, screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import type { ReactNode } from "react";
import { expect, it, vi } from "vitest";
import {
  LocalCliConsentDialog,
  type LocalCliConsentDialogProps,
} from "../LocalCliConsentDialog";

// The sheet before a Task runs with a coding tool on this Mac (REQ-GOV-05): what it says, that
// only a press of Run confirms, and that it shows exactly what its parent (Main's snapshot)
// gives it. The station checks the binding.

function sheet(
  props: Partial<LocalCliConsentDialogProps> = {},
  { locale }: { locale?: "zh-CN" } = {}
) {
  // Each press is on its way until the test answers it.
  const presses: { resolve: () => void; reject: (error: Error) => void }[] = [];
  const handlers = {
    onRuntimeChange: vi.fn(),
    onChangeDirectory: vi.fn(),
    onSubmit: vi.fn(
      () => new Promise<void>((resolve, reject) => presses.push({ resolve, reject }))
    ),
    onCancel: vi.fn(),
    onOpenSettings: vi.fn(),
  };
  const all: LocalCliConsentDialogProps = {
    isOpen: true,
    user: "Lin Chen",
    workspaceName: "Acme",
    deviceName: "Lin’s MacBook Pro",
    runtimes: ["claude", "codex", "dsh"],
    runtime: "codex",
    accountSource: "local_cli",
    targetDir: "/Users/lin/code/acme-web",
    ...handlers,
    ...props,
  };
  const view = render(
    <LocalCliConsentDialog {...all} />,
    locale
      ? {
          wrapper: ({ children }: { children: ReactNode }) => (
            <CommaI18nProvider locale={locale}>{children}</CommaI18nProvider>
          ),
        }
      : {}
  );
  return {
    ...handlers,
    user: userEvent.setup(),
    show: (next: Partial<LocalCliConsentDialogProps>) =>
      view.rerender(<LocalCliConsentDialog {...all} {...next} />),
    /** The last press is answered: it went through or was refused, or, given an error, it failed. */
    answer: (error?: Error) =>
      act(async () => {
        const press = presses.at(-1)!;
        if (error) press.reject(error);
        else press.resolve();
      }),
  };
}

it("names the Mac, the tool, the folder, who it runs as and whose account, and waits for Run", async () => {
  const t = sheet();
  const shown = within(
    screen.getByRole("dialog", { name: "Run on Lin’s MacBook Pro" })
  );
  // Multiple tools are offered in a logo dropdown.
  const trigger = shown.getByRole("button", { name: /Coding tool/i });
  expect(trigger).toHaveTextContent("Codex");
  const folderGroup = within(shown.getByRole("group", { name: "Folder" }));
  expect(folderGroup.getByText("/Users/lin/code/acme-web")).toBeInTheDocument();
  // One quiet line: who, in which workspace, whose sign-in, and that it is remembered.
  expect(
    shown.getByText(
      "As Lin Chen in Acme, with your Codex sign-in and quota. Remembered for next time."
    )
  ).toBeInTheDocument();

  // Never by itself, and never by Enter.
  await t.user.keyboard("{Enter}");
  expect(t.onSubmit).not.toHaveBeenCalled();

  await t.user.click(trigger);
  const listbox = screen.getByRole("listbox");
  expect(
    within(listbox)
      .getAllByRole("option")
      .map((each) => each.textContent)
  ).toEqual(["Claude Code", "Codex", "DeepSeek"]);
  await t.user.click(within(listbox).getByRole("option", { name: "DeepSeek" }));
  expect(t.onRuntimeChange).toHaveBeenCalledExactlyOnceWith("dsh");
  await t.user.click(folderGroup.getByRole("button", { name: "Change…" }));
  expect(t.onChangeDirectory).toHaveBeenCalledOnce();
});

it("says whose account the tool on screen uses, claiming neither when the station does not say", () => {
  const t = sheet({ runtime: "dsh", accountSource: "workspace" });
  expect(
    screen.getByText(
      "As Lin Chen in Acme, with the Workspace’s account and quota. Remembered for next time."
    )
  ).toBeInTheDocument();
  t.show({ runtime: "dsh", accountSource: undefined });
  expect(
    screen.getByText(
      "As Lin Chen in Acme, with the account or model DeepSeek is set up with. Remembered for next time."
    )
  ).toBeInTheDocument();
});

it("confirms once per press, waits until it is answered, and says when it did not go through", async () => {
  const t = sheet();
  await t.user.dblClick(screen.getByRole("button", { name: "Run" }));
  expect(t.onSubmit).toHaveBeenCalledOnce();
  t.show({ busy: true });
  // Run keeps its look and turns, as every action on its way does; nothing else is pressed.
  const run = screen.getByRole("button", { name: "Run" });
  expect(run).toHaveAttribute("aria-disabled", "true");
  expect(run.querySelector(".motion-safe\\:animate-spin")).not.toBeNull();
  await t.user.click(run);
  expect(t.onSubmit).toHaveBeenCalledOnce();
  expect(screen.getByRole("button", { name: "Cancel" })).toBeDisabled();
  t.show({
    busy: false,
    error: "Couldn’t confirm it started. Try again. It won’t run twice.",
  });
  expect(screen.getByRole("alert")).toHaveTextContent("Couldn’t confirm it started.");
  // Until its answer comes, the press is still on its way.
  expect(screen.getByRole("button", { name: "Cancel" })).toBeDisabled();
  await t.answer();
  await t.user.click(screen.getByRole("button", { name: "Run" }));
  expect(t.onSubmit).toHaveBeenCalledTimes(2);
});

it("gives every control back once a press is answered, with nothing else changed", async () => {
  // Refused before anything was busy (a sheet Main has moved past), or failed on its way: the
  // parent's busy and line stay as they were.
  const t = sheet();
  await t.user.click(screen.getByRole("button", { name: "Run" }));
  expect(screen.queryByRole("button", { name: "Dismiss" })).not.toBeInTheDocument();
  await t.answer();
  expect(screen.getByRole("button", { name: "Cancel" })).toBeEnabled();
  expect(screen.getByRole("button", { name: "Dismiss" })).toBeInTheDocument();
  await t.user.click(screen.getByRole("button", { name: "Run" }));
  await t.answer(new Error("No answer from Main"));
  expect(screen.getByRole("button", { name: "Cancel" })).toBeEnabled();
  await t.user.click(screen.getByRole("button", { name: "Run" }));
  expect(t.onSubmit).toHaveBeenCalledTimes(3);
});

it("in Settings, saves the tool and folder for later runs and starts nothing", async () => {
  const t = sheet({ purpose: "choose" });
  expect(screen.queryByRole("button", { name: "Run" })).not.toBeInTheDocument();
  // Saving is the remembering: the line says only who and whose account.
  expect(
    screen.getByText("As Lin Chen in Acme, with your Codex sign-in and quota.")
  ).toBeInTheDocument();
  await t.user.click(screen.getByRole("button", { name: "Save" }));
  expect(t.onSubmit).toHaveBeenCalledOnce();
  t.show({ purpose: "choose", busy: true });
  expect(screen.getByRole("button", { name: "Save" })).toHaveAttribute(
    "aria-disabled",
    "true"
  );
});

it("in Chinese, sets a name apart from the words around it only where Han meets Latin", () => {
  const t = sheet(
    { user: "陈琳", deviceName: "陈琳的 MacBook Pro" },
    { locale: "zh-CN" }
  );
  expect(
    screen.getByRole("dialog", { name: "在陈琳的 MacBook Pro 上运行" })
  ).toHaveTextContent(
    "以陈琳（Acme）的身份运行，使用你的 Codex 登录与额度。之后直接沿用这个选择。"
  );
  expect(screen.getByRole("group", { name: "工作目录" })).toBeInTheDocument();
  t.show({ user: "Lin Chen", deviceName: "Lin’s MacBook Pro" });
  expect(
    screen.getByRole("dialog", { name: "在 Lin’s MacBook Pro 上运行" })
  ).toHaveTextContent(
    "以 Lin Chen（Acme）的身份运行，使用你的 Codex 登录与额度。之后直接沿用这个选择。"
  );
});

it("names the one tool that can run here, with nothing to switch", () => {
  sheet({ runtimes: ["dsh"], runtime: "dsh", accountSource: "workspace" });
  expect(
    screen.queryByRole("button", { name: /Coding tool/i })
  ).not.toBeInTheDocument();
  expect(screen.getByText("DeepSeek")).toBeInTheDocument();
});

it("shows Antigravity and degrades gracefully for unknown station runtimes", async () => {
  const t = sheet({
    runtimes: ["claude", "dsh", "agy", "future_cli"],
    runtime: "agy",
    accountSource: "local_cli",
  });
  const trigger = screen.getByRole("button", { name: /Coding tool/i });
  expect(trigger).toHaveTextContent("Antigravity");
  expect(
    screen.getByText(
      "As Lin Chen in Acme, with your Antigravity sign-in and quota. Remembered for next time."
    )
  ).toBeInTheDocument();
  await t.user.click(trigger);
  const listbox = screen.getByRole("listbox");
  expect(
    within(listbox)
      .getAllByRole("option")
      .map((each) => each.textContent)
  ).toEqual(["Claude Code", "DeepSeek", "Antigravity", "Future_cli"]);
  await t.user.click(within(listbox).getByRole("option", { name: "Future_cli" }));
  expect(t.onRuntimeChange).toHaveBeenCalledExactlyOnceWith("future_cli");
});

it("cannot run before a folder is chosen, or with a tool that cannot run here", async () => {
  const t = sheet({ targetDir: "" });
  const folderGroup = within(screen.getByRole("group", { name: "Folder" }));
  expect(folderGroup.getByText("No folder chosen yet")).toBeInTheDocument();
  expect(screen.getByRole("button", { name: "Run" })).toBeDisabled();
  await t.user.click(folderGroup.getByRole("button", { name: "Choose folder…" }));
  expect(t.onChangeDirectory).toHaveBeenCalledOnce();
  t.show({ targetDir: "/Users/lin/code/acme-web", runtime: "cursor" });
  expect(screen.getByRole("button", { name: "Run" })).toBeDisabled();
  expect(t.onSubmit).not.toHaveBeenCalled();
});

it("points to Settings when no tool can run on this Mac", async () => {
  const t = sheet({ runtimes: [] });
  expect(
    screen.getByRole("dialog", { name: "Run on Lin’s MacBook Pro" })
  ).toHaveTextContent("No coding tool is on and set up on this Mac yet.");
  expect(screen.queryByRole("button", { name: "Run" })).not.toBeInTheDocument();
  await t.user.click(screen.getByRole("button", { name: "Open Settings" }));
  expect(t.onOpenSettings).toHaveBeenCalledOnce();
  expect(t.onSubmit).not.toHaveBeenCalled();
});
