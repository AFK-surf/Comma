import { useState } from "react";
import type { Meta, StoryObj } from "@storybook/react-vite";
import { expect, userEvent, within } from "storybook/test";
import {
  AiInput,
  createAiInputRichValue,
  type AiInputRichValue,
} from "@comma/ui/components/ai-input";
import { Avatar } from "@comma/ui/components/avatar";
import { peopleMentionMenu } from "./peopleMentionMenu";

const group = peopleMentionMenu(
  [
    { userId: "usr_cat", name: "CatsJuice", email: "cats@cue.surf" },
    { userId: "usr_px", name: "Peng Xiao", email: "peng@cue.surf" },
    { userId: "usr_alice", name: "Alice", email: "alice@cue.surf" },
  ],
  [
    {
      grantId: "trg_px",
      userId: "usr_px",
      name: "Peng Xiao",
      workspace: "Peng's Workspace",
      full: false,
      email: "peng@cue.surf",
    },
    {
      grantId: "trg_cat",
      userId: "usr_cat",
      name: "CatsJuice",
      workspace: "Cats Workspace",
      full: false,
      email: "cats@cue.surf",
    },
  ],
  {
    peopleGroupLabel: "People",
    collaborateLabel: "Collaborate",
    collaborateHint:
      "Start one task together. You both can talk to Comma and see how it goes.",
    requestLabel: "Request their Comma",
    requestHint:
      "Hand this to their Comma. Once they accept, their Comma does it and sends you the result.",
    noResultsLabel: "No results",
  },
  (person) => <Avatar alt="" name={person.name} size="xs" />
);

const meta = {
  title: "App/Chat/People mention menu",
  component: AiInput,
} satisfies Meta<typeof AiInput>;
export default meta;
type Story = StoryObj<typeof meta>;

function PeopleMentionInput() {
  const [value, setValue] = useState<AiInputRichValue>(() =>
    createAiInputRichValue([])
  );
  return (
    <div className="flex min-h-96 items-end pb-xl" style={{ width: 640 }}>
      <AiInput
        menuRegistrations={[
          { id: "mentions", trigger: "@", label: "People", groups: [group] },
        ]}
        richValue={value}
        onRichValueChange={setValue}
      />
    </div>
  );
}

export const CollaborateAndRequest: Story = {
  tags: ["browser"],
  render: () => <PeopleMentionInput />,
  play: async ({ canvasElement }) => {
    const canvas = within(canvasElement);
    const editor = canvas.getByRole("textbox", { name: "AI prompt" });
    await userEvent.click(editor);
    await userEvent.type(editor, "@");
    await expect(canvas.getByRole("option", { name: "CatsJuice" })).toBeVisible();
    await expect(canvas.getByRole("option", { name: "Peng Xiao" })).toBeVisible();

    // Selecting a person opens the second-level Collaborate / Request menu.
    await userEvent.keyboard("{Enter}");
    await expect(canvas.getByRole("combobox", { name: "CatsJuice" })).toHaveFocus();
    await expect(canvas.getByRole("option", { name: "Collaborate" })).toBeVisible();
    await expect(
      canvas.getByRole("option", { name: "Request their Comma" })
    ).toBeVisible();
    await userEvent.keyboard("{Enter}");
    await expect(editor).toHaveTextContent("CatsJuice");

    // Choosing Request their Comma from the second level.
    await userEvent.type(editor, " @peng");
    await userEvent.keyboard("{Enter}{ArrowDown}{Enter}");
    await expect(editor).toHaveTextContent("Peng Xiao");

    // A person with only one available action is picked directly.
    await userEvent.type(editor, " @alice");
    await userEvent.keyboard("{Enter}");
    await expect(editor).toHaveTextContent("Alice");
  },
};

export const Preview: Story = { render: () => <PeopleMentionInput /> };
