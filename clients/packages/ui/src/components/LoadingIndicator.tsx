import { LoadingCircleIcon } from "./icons";
import { cx } from "./utils";

export function LoadingIndicator({
  label,
  iconClassName = "size-4",
}: {
  label: string;
  iconClassName?: string;
}) {
  return (
    <output aria-label={label} aria-busy="true" className="inline-flex align-middle">
      <LoadingCircleIcon
        className={cx(iconClassName, "motion-safe:animate-spin")}
        aria-hidden="true"
      />
    </output>
  );
}
