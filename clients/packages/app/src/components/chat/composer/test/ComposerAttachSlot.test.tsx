import { render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { expect, it } from "vitest";
import { Composer } from "../Composer";
import { fixedDraftSource } from "../conversationDraft";

function renderComposer(props: Partial<Parameters<typeof Composer>[0]>) {
  const core = createScriptedCore({ values: () => undefined, calls: () => null });
  return render(
    core.wrap(
      <Composer
        draftSource={fixedDraftSource("")}
        onDraftChange={() => {}}
        onSend={() => {}}
        submitDisabled={false}
        {...props}
      />
    )
  );
}

it("keeps the add button in place, disabled, while Home's chat takes no files yet", () => {
  renderComposer({ keepAttachSlot: true });
  expect(screen.getByRole("button", { name: "Add attachment" })).toBeDisabled();
});

it("adds files once the surface takes them", () => {
  renderComposer({ keepAttachSlot: true, onAttachFiles: () => {} });
  expect(screen.getByRole("button", { name: "Add attachment" })).toBeEnabled();
});

it("shows no add button where a surface never takes files", () => {
  renderComposer({});
  expect(screen.queryByRole("button", { name: "Add attachment" })).toBeNull();
});
