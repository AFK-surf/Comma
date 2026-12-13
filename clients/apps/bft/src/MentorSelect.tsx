import { SearchSelect } from "@comma/ui/components/dropdown";
import { messages } from "./messages";
import { personLabel, personMatches, type HireOptions } from "./operatorModel";
import { FieldError } from "./settingsForm";

const t = messages.operators;

type Person = HireOptions["members"][number];

/**
 * Picks an optional colleague mentor from the organization's members, with
 * "No mentor" first. `value` is "" for none; the lead is not offered.
 */
export function MentorSelect({
  label,
  members,
  value,
  current,
  leadId,
  hint,
  error,
  disabled,
  onChange,
}: {
  label: string;
  members: Person[];
  value: string;
  /** The mentor already set, shown even when the list does not hold them. */
  current?: Person | null;
  leadId?: string | null;
  hint?: string;
  error: string | undefined;
  disabled: boolean;
  onChange: (id: string) => void;
}) {
  const chosen =
    members.find((member) => member.id === value) ??
    (current && current.id === value ? current : undefined);
  return (
    <>
      <SearchSelect
        className="bft-form-field"
        disabled={disabled}
        display={chosen ? personLabel(chosen) : t.mentorNoneOption}
        emptyText={t.leadNone}
        items={(query) => [
          ...(query.trim() ? [] : [{ id: "", label: t.mentorNoneOption }]),
          ...members
            .filter((member) => member.id !== leadId && personMatches(member, query))
            .map((member) => ({
              id: member.id,
              label: member.name ?? member.email,
              detail: member.email,
            })),
        ]}
        label={label}
        muted={!chosen}
        onChange={onChange}
        searchPlaceholder={t.leadSearch}
        value={value}
        {...(hint ? { hint } : {})}
      />
      <FieldError message={error} />
    </>
  );
}
