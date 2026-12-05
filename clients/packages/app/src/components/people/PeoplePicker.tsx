import type { TaskRequestContact } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { PlusIcon } from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { cx } from "@comma/ui/components/utils";
import { spacing } from "@comma/ui/tokens";
import { Button as AriaButton } from "react-aria-components";
import { UserAvatar } from "../UserAvatar";
import { useAvatarUrl } from "../useProfileAvatarUrl";
import type { ReactNode } from "react";
import { AvatarStack, type Face } from "./AvatarStack";

const nameOf = (person: { name: string | null; email: string | null }) =>
  person.name || person.email || "";

/** Who a Task together is with, as their faces: pressed, everyone in People to check or uncheck. */
export function PeoplePicker({
  emails,
  everyone,
  faces,
  isDisabled = false,
  label,
  onChange,
  people,
}: {
  /** Addresses invited, listed checked: unchecking one takes it off. */
  emails: readonly string[];
  everyone: readonly TaskRequestContact[];
  /** Everyone it is with: People picked, and addresses invited. */
  faces: readonly Face[];
  isDisabled?: boolean;
  /** Words after the faces, such as who it is with or what to press. */
  label?: ReactNode;
  onChange: (ids: readonly string[]) => void;
  people: readonly TaskRequestContact[];
}) {
  const m = useCommaMessages();
  return (
    <MenuTrigger>
      <AriaButton
        aria-label={m.people_add_people()}
        className={({ isFocusVisible }) =>
          cx(
            "flex h-7 cursor-default items-center gap-sm rounded-full border-0 bg-transparent ps-xxs pe-sm text-sm text-secondary outline-none hover:bg-sidebar-bg-item",
            isFocusVisible && "shadow-focus-gray"
          )
        }
        data-testid="people-together-with"
        isDisabled={isDisabled}
      >
        {/* No one yet: the stack takes no room before the plus, and stays mounted so a first face still grows in. */}
        <span className={faces.length > 0 ? "contents" : "hidden"}>
          <AvatarStack animate people={faces} surface="popup" />
        </span>
        <span className="flex size-5 items-center justify-center rounded-full border-[0.5px] border-dashed border-primary text-tertiary">
          <PlusIcon className="size-3" />
        </span>
        {label}
      </AriaButton>
      <MenuPopover offset={spacing.xs} placement="top start">
        <Menu
          aria-label={m.people_add_people()}
          className="min-w-60"
          disallowEmptySelection
          onSelectionChange={(keys) => {
            if (keys === "all") return;
            onChange([...keys].map(String));
          }}
          selectedKeys={[...people.map((p) => p.id), ...emails]}
          selectionMode="multiple"
        >
          {everyone.map((person) => (
            <MenuItem
              icon={<PickerAvatar person={person} />}
              id={person.id}
              key={person.id}
              selectionIndicator="check"
              textValue={nameOf(person)}
            >
              {nameOf(person)}
            </MenuItem>
          ))}
          {emails.map((email) => (
            <MenuItem
              icon={<UserAvatar displayName="@" email={email} size="compact" />}
              id={email}
              key={email}
              selectionIndicator="check"
              textValue={email}
            >
              {email}
            </MenuItem>
          ))}
        </Menu>
      </MenuPopover>
    </MenuTrigger>
  );
}

function PickerAvatar({ person }: { person: TaskRequestContact }) {
  const url = useAvatarUrl(person.avatar ?? undefined);
  return (
    <UserAvatar
      {...(url ? { avatarUrl: url } : {})}
      displayName={nameOf(person)}
      email={person.email ?? ""}
      size="compact"
    />
  );
}
