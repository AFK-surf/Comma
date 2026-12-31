import { useCommaMessages } from "@comma/i18n/react";
import type { HTMLAttributes, ReactNode } from "react";
import { cx } from "../utils";
import { badgeDotColorClasses, sizeClasses, typeClasses } from "./styles";
import type { BadgeColor, BadgeSize, BadgeType } from "./styles";

export interface BadgeProps extends HTMLAttributes<HTMLSpanElement> {
  color?: BadgeColor;
  size?: BadgeSize;
  type?: BadgeType;
  dot?: boolean;
  children?: ReactNode;
}

export const Badge = ({
  color = "gray",
  size = "sm",
  type = "pill-color",
  dot = false,
  className,
  children,
  ...rest
}: BadgeProps) => {
  const messages = useCommaMessages();
  return (
    <span
      className={cx(
        "inline-flex items-center whitespace-nowrap",
        type !== "status" && ["gap-1 font-medium", sizeClasses[size]].join(" "),
        typeClasses[type](color),
        className
      )}
      {...rest}
    >
      {dot && (
        <span
          aria-hidden
          className={cx("size-1.5 shrink-0 rounded-full", badgeDotColorClasses[color])}
        />
      )}
      {children ?? messages.task_panel_label()}
    </span>
  );
};

export type { BadgeColor, BadgeSize, BadgeType };
