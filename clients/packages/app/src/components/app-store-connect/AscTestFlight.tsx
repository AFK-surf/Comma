// TestFlight in the sidebar: get a build to its testers fast and right.
//
// - Share: the public link of each group that has one, copied in one press.
// - Builds: newest first. A build opens to what its testers read, the groups it goes to (added or taken back at
//   once), the step it waits for (Beta review) and, last, making it expire.
// - Testers: each group opens to the people in it, its public link and its limit, and an invitation into it.
//
// A change that can be taken back (a group for a build, a link on or off, a limit) is made at once and shows at
// once; one that cannot (Beta review, expiring, removing a tester) asks first. A refusal puts the view back.
import { useCall } from "@comma/core-client";
import type {
  AscBetaGroup,
  AscBetaTester,
  AscBuild,
  AscStatus,
  AscTestflight,
} from "@comma/core/contract";
import { formatDate } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { Collapse, CollapseContent } from "@comma/ui/components/collapse";
import {
  CheckIcon,
  ChevronRightSmallIcon,
  CopyIcon,
  InviteIcon,
  LoadingCircleIcon,
  PeopleGroupIcon,
  PlusSmallIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuTrigger,
  menuCompactClasses,
} from "@comma/ui/components/menu";
import { TitleSwap } from "@comma/ui/components/title-swap";
import { toast } from "@comma/ui/components/toast";
import { Tag } from "@comma/ui/components/tag";
import { Toggle } from "@comma/ui/components/toggle";
import { Tooltip } from "@comma/ui/components/tooltip";
import { cx } from "@comma/ui/components/utils";
import { useEffect, useRef, useState, type ReactNode } from "react";
import { Button as AriaButton } from "react-aria-components";
import { openUrlInExternalBrowser } from "../chat/thread/inline/linkActions";
import {
  AscAutoHeight,
  AscNotice,
  AscSection,
  AscState,
  AscSurface,
  AscTag,
  AscTags,
  AscTextAction,
  AscTrail,
  AscWell,
  ascPressRow,
  useAscConfirm,
  useAscCopy,
} from "./AscKit";
import "./AscTestFlight.css";

/** Builds shown before "Show all": the ones a team still tests. */
const FIRST_BUILDS = 5;
/** A build this close to expiring says so in its row. */
const EXPIRY_WARNING_DAYS = 14;

const buildName = (build: AscBuild) =>
  `${build.app_version ?? "?"} (${build.build_number ?? "?"})`;

/** The state a build's testers see: external testing's once it is in an external group, else internal testing's. */
const buildTesting = (build: AscBuild) => {
  const external = build.beta_groups.some((group) => !group.is_internal_group);
  if (build.expired) return { external, state: "EXPIRED" };
  if (build.processing_state && build.processing_state !== "VALID")
    return { external, state: build.processing_state };
  return {
    external,
    state: external ? build.external_build_state : build.internal_build_state,
  };
};

/** A build in an external group that Apple has not reviewed yet: external testers wait for this step. */
const awaitsBetaSubmission = (build: AscBuild) =>
  !build.expired &&
  build.beta_groups.some((group) => !group.is_internal_group) &&
  (build.external_build_state === "READY_FOR_BETA_SUBMISSION" ||
    build.external_build_state === "MISSING_EXPORT_COMPLIANCE");

const noteOf = (build: AscBuild, locale: string) =>
  build.what_to_test.find((loc) => loc.locale === locale) ??
  build.what_to_test.find((loc) => loc.whats_new) ??
  build.what_to_test[0];

const personName = (tester: AscBetaTester) =>
  [tester.first_name, tester.last_name].filter(Boolean).join(" ") || tester.email || "";

/** A group that gets every build by itself: a build cannot be added to or taken from it. */
const getsEveryBuild = (group: AscBetaGroup | undefined) =>
  Boolean(group?.is_internal_group && group.has_access_to_all_builds);

/**
 * Makes a change that can be taken back at once (`asc.act`): the view shows it before App Store Connect answers,
 * and a refusal puts it back and says so. What is under way is known by its key until it is answered.
 */
function useTestFlightAct(workspace: string) {
  const call = useCall();
  const messages = useCommaMessages();
  const [pending, setPending] = useState<ReadonlySet<string>>(new Set());
  const act = (
    key: string,
    op: "builds" | "groups" | "testers",
    body: Record<string, unknown>,
    done?: { title: () => string; undo?: () => void }
  ) => {
    setPending((was) => new Set(was).add(key));
    call("asc.act", { workspace, view: "testflight", op, body })
      .then(
        () => {
          if (!done) return;
          toast.success(
            done.title,
            done.undo
              ? {
                  actions: [
                    { label: () => messages.asc_tf_undo(), onPress: done.undo },
                  ],
                }
              : undefined
          );
        },
        () => toast.error(messages.asc_action_reverted())
      )
      .finally(() =>
        setPending((was) => {
          const next = new Set(was);
          next.delete(key);
          return next;
        })
      );
  };
  return { act, pending };
}

/** Copies the link: its icon turns into a green tick and its word into "Copied", for a moment. */
function CopyLinkButton({ link }: { link: string }) {
  const messages = useCommaMessages();
  const { copied, copy } = useAscCopy(link);
  return (
    <AscTextAction
      className="h-7 text-secondary"
      label={copied ? messages.asc_tf_copied() : messages.asc_tf_copy_link()}
      onPress={copy}
    >
      <span aria-hidden className="comma-asc-swap size-3.5">
        <span className="flex" data-shown={!copied}>
          <CopyIcon className="size-3.5" />
        </span>
        <span className="flex text-fg-success-primary" data-shown={copied}>
          <CheckIcon className="size-3.5" />
        </span>
      </span>
      <span aria-hidden className="comma-asc-swap">
        <span data-shown={!copied}>{messages.asc_tf_copy()}</span>
        <span data-shown={copied}>{messages.asc_tf_copied()}</span>
      </span>
    </AscTextAction>
  );
}

/**
 * One group's public link, as one card: the group and how many joined of how many it lets in (with a groove that
 * fills to it), then the link in a well with the press that copies it. One edge, never a box in a box.
 */
function PublicLink({ group }: { group: AscBetaGroup }) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const link = group.public_link!;
  const limit = group.public_link_limit_enabled ? group.public_link_limit : null;
  const number = new Intl.NumberFormat(locale);
  return (
    <AscSurface className="flex flex-col gap-md" hero>
      <div className="flex min-w-0 flex-col gap-sm">
        <div className="flex min-w-0 items-center justify-between gap-md">
          <span className="truncate text-sm font-semibold text-primary">
            {group.name}
          </span>
          <TitleSwap
            className="shrink-0 text-xs text-tertiary tabular-nums"
            identity={group.id}
            text={
              limit
                ? messages.asc_tf_link_joined_of({
                    count: number.format(group.tester_count),
                    limit: number.format(limit),
                  })
                : messages.asc_tf_link_joined({ count: group.tester_count })
            }
          />
        </div>
        {limit ? (
          <span
            aria-hidden
            className="comma-asc-track block h-1 overflow-hidden rounded-full"
          >
            <span
              className="block h-full rounded-full bg-fg-primary"
              style={{ width: `${Math.min(100, (group.tester_count / limit) * 100)}%` }}
            />
          </span>
        ) : null}
      </div>
      <AscWell className="flex min-w-0 items-center gap-sm py-xs pl-md pr-xs">
        <Tooltip content={messages.asc_tf_open_in_browser()}>
          <AriaButton
            className="min-w-0 flex-1 cursor-pointer truncate rounded-xs text-left font-mono text-xs text-secondary outline-none hover:text-primary focus-visible:shadow-focus-gray"
            onPress={() => void openUrlInExternalBrowser(link)}
          >
            {link.replace(/^https?:\/\//, "")}
          </AriaButton>
        </Tooltip>
        <CopyLinkButton link={link} />
      </AscWell>
    </AscSurface>
  );
}

/** A small label over a part of an open row, with what acts on that part at its end. */
function Part({
  label,
  action,
  children,
}: {
  label: ReactNode;
  action?: ReactNode;
  children: ReactNode;
}) {
  return (
    <div className="flex flex-col gap-xs">
      <div className="flex h-6 items-center justify-between gap-md">
        <span className="text-xs font-medium text-tertiary">{label}</span>
        {action ? (
          <span className="-mr-sm flex shrink-0 items-center">{action}</span>
        ) : null}
      </div>
      {children}
    </div>
  );
}

/** A row that opens what is under it: hover lights it past the content edge, a press sinks it. */
function OpenRow({
  expanded,
  onToggle,
  title,
  subtitle,
  trailing,
  dim,
  data,
}: {
  expanded: boolean;
  onToggle: () => void;
  title: ReactNode;
  subtitle: ReactNode;
  trailing: ReactNode;
  dim?: boolean;
  data: Record<string, string>;
}) {
  return (
    <button
      aria-expanded={expanded}
      className={cx(ascPressRow, "items-center")}
      onClick={onToggle}
      type="button"
      {...data}
    >
      <span className="flex min-w-0 flex-1 flex-col gap-xs">
        <span
          className={cx(
            "truncate text-sm font-medium tabular-nums",
            dim ? "text-tertiary" : "text-primary"
          )}
        >
          {title}
        </span>
        <AscTags>{subtitle}</AscTags>
      </span>
      <AscTrail>{trailing}</AscTrail>
    </button>
  );
}

/** The chevron of a row that opens, or a spinner in its place while a change to the row is under way. */
function RowEnd({ busy, label }: { busy: boolean; label: string }) {
  return (
    <span className="comma-asc-swap size-4 text-quaternary">
      <span className="flex" data-shown={!busy}>
        <ChevronRightSmallIcon className="comma-asc-disclosure size-4" />
      </span>
      <span aria-hidden={!busy} className="flex" data-shown={busy}>
        <LoadingCircleIcon
          aria-label={busy ? label : undefined}
          className="size-4 motion-safe:animate-spin"
        />
      </span>
    </span>
  );
}

/**
 * The groups a build goes to, as tags: one added here grows in, one taken back shrinks away, and the menu adds or
 * takes back any of them. A group that gets every build by itself is shown, and neither added nor taken back.
 */
function BuildGroups({
  build,
  groups,
  onAdd,
  onRemove,
}: {
  build: AscBuild;
  groups: AscBetaGroup[];
  onAdd: (id: string) => void;
  onRemove: (id: string) => void;
}) {
  const messages = useCommaMessages();
  const ids = build.beta_groups.map((group) => group.id);
  // Only what the person adds or takes back here moves; groups the read brings appear as they are.
  const [fresh, setFresh] = useState<ReadonlySet<string>>(new Set());
  const [leaving, setLeaving] = useState<ReadonlySet<string>>(new Set());
  const timers = useRef(new Map<string, CancelUiTimer>());
  useEffect(() => {
    const map = timers.current;
    return () => {
      for (const cancel of map.values()) cancel();
    };
  }, []);
  const add = (id: string) => {
    setFresh((was) => new Set(was).add(id));
    onAdd(id);
  };
  const remove = (id: string) => {
    setLeaving((was) => new Set(was).add(id));
    timers.current.get(id)?.();
    timers.current.set(
      id,
      uiClock.after(150, () => {
        timers.current.delete(id);
        setLeaving((was) => {
          const next = new Set(was);
          next.delete(id);
          return next;
        });
        setFresh((was) => {
          const next = new Set(was);
          next.delete(id);
          return next;
        });
        onRemove(id);
      })
    );
  };
  const byId = new Map(groups.map((group) => [group.id, group]));
  const auto = groups.filter(getsEveryBuild).map((group) => group.id);
  return (
    <Part
      action={
        <MenuTrigger>
          <AriaButton
            className={cx(
              "comma-asc-pressable inline-flex h-6 items-center gap-xxs rounded-sm pl-xs pr-sm text-xs font-medium text-secondary outline-none",
              "hover:bg-[color:color-mix(in_oklab,currentColor_9%,transparent)] data-[pressed]:bg-[color:color-mix(in_oklab,currentColor_12%,transparent)] focus-visible:shadow-focus-gray"
            )}
          >
            <PlusSmallIcon aria-hidden className="size-4" />
            {messages.asc_tf_add_group()}
          </AriaButton>
          <MenuPopover placement="bottom end">
            <Menu
              aria-label={messages.asc_tf_add_group()}
              className={menuCompactClasses}
              disabledKeys={auto}
              onSelectionChange={(keys) => {
                const selected =
                  keys === "all"
                    ? new Set(groups.map((group) => group.id))
                    : new Set(Array.from(keys, String));
                for (const group of groups) {
                  if (auto.includes(group.id)) continue;
                  const has = ids.includes(group.id);
                  if (selected.has(group.id) && !has) add(group.id);
                  if (!selected.has(group.id) && has) remove(group.id);
                }
              }}
              selectedKeys={[...new Set([...ids, ...auto])]}
              selectionMode="multiple"
              shouldCloseOnSelect={false}
            >
              {groups.map((group) => (
                <MenuItem
                  id={group.id}
                  key={group.id}
                  note={
                    getsEveryBuild(group)
                      ? messages.asc_tf_gets_every_build()
                      : group.is_internal_group
                        ? messages.asc_tf_internal()
                        : messages.asc_tf_external()
                  }
                  selectionIndicator="checkbox"
                  textValue={group.name ?? ""}
                >
                  {group.name}
                </MenuItem>
              ))}
            </Menu>
          </MenuPopover>
        </MenuTrigger>
      }
      label={messages.asc_tf_groups()}
    >
      {ids.length === 0 ? (
        <p className="m-0 text-sm text-tertiary">{messages.asc_tf_groups_none()}</p>
      ) : (
        <div className="flex flex-wrap gap-xs">
          {build.beta_groups.map((ref) => {
            const group = byId.get(ref.id);
            const fixed = getsEveryBuild(group);
            return (
              <Tag
                className="comma-asc-tf-tag comma-asc-tag border-0"
                data-enter={fresh.has(ref.id) ? "" : undefined}
                data-leaving={leaving.has(ref.id) ? "" : undefined}
                key={ref.id}
                {...(fixed ? {} : { onRemove: () => remove(ref.id) })}
                size="sm"
              >
                {ref.name}
              </Tag>
            );
          })}
        </div>
      )}
    </Part>
  );
}

function BuildDetails({
  build,
  data,
  primaryLocale,
  ask,
  act,
}: {
  build: AscBuild;
  data: AscTestflight;
  primaryLocale: string;
  ask: ReturnType<typeof useAscConfirm>["ask"];
  act: ReturnType<typeof useTestFlightAct>["act"];
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const note = noteOf(build, primaryLocale);
  const name = buildName(build);
  const groupName = (id: string) =>
    data.beta_groups.find((group) => group.id === id)?.name ?? "";
  const editNotes = () =>
    ask({
      title: messages.asc_tf_wtt_title(),
      subject: { label: messages.asc_subject_build(), value: name },
      description: messages.asc_tf_wtt_desc(),
      confirmLabel: messages.asc_save(),
      input: {
        label: messages.asc_tf_what_to_test(),
        field: "whats_new",
        initial: note?.whats_new ?? "",
        multiline: true,
        placeholder: messages.asc_tf_wtt_placeholder(),
      },
      view: "testflight",
      op: "builds",
      body: {
        action: "set_what_to_test",
        build_id: build.id,
        locale: note?.locale ?? primaryLocale,
      },
      done: messages.asc_done_saved(),
    });
  const addGroup = (id: string) =>
    act(
      build.id,
      "builds",
      { action: "add_to_groups", build_id: build.id, beta_group_ids: [id] },
      { title: () => messages.asc_tf_given_to({ group: groupName(id) }) }
    );
  const removeGroup = (id: string) =>
    act(
      build.id,
      "builds",
      { action: "remove_from_groups", build_id: build.id, beta_group_ids: [id] },
      {
        title: () => messages.asc_tf_taken_back({ group: groupName(id) }),
        undo: () => addGroup(id),
      }
    );
  const submit = () =>
    ask({
      title: messages.asc_tf_submit_title(),
      subject: { label: messages.asc_subject_build(), value: name },
      description: messages.asc_tf_submit_desc(),
      confirmLabel: messages.asc_tf_submit(),
      view: "testflight",
      op: "builds",
      body: { action: "submit_beta_review", build_id: build.id },
      done: messages.asc_tf_submitted(),
    });
  const expire = () =>
    ask({
      title: messages.asc_tf_expire_title(),
      subject: { label: messages.asc_subject_build(), value: name },
      description: messages.asc_tf_expire_desc(),
      confirmLabel: messages.asc_tf_expire_confirm(),
      destructive: true,
      view: "testflight",
      op: "builds",
      body: { action: "expire", build_id: build.id },
      done: messages.asc_tf_expired_done(),
    });
  const uploaded = build.uploaded_date
    ? formatDate(Date.parse(build.uploaded_date), locale, {
        month: "short",
        day: "numeric",
      })
    : null;

  return (
    <div className="flex flex-col gap-lg px-lg pb-lg pt-xs">
      {awaitsBetaSubmission(build) ? (
        <AscWell className="flex flex-col items-start gap-md p-md">
          <p className="m-0 text-pretty text-sm text-secondary">
            {messages.asc_tf_needs_review()}
          </p>
          <Button hierarchy="primary-gray" onPress={submit} size="medium">
            {messages.asc_tf_submit()}
          </Button>
        </AscWell>
      ) : null}
      <Part
        action={
          build.expired ? null : (
            <AscTextAction
              className="text-secondary"
              label={messages.asc_tf_edit_what_to_test()}
              onPress={editNotes}
            >
              {messages.asc_tf_edit()}
            </AscTextAction>
          )
        }
        label={messages.asc_tf_what_to_test()}
      >
        <AscAutoHeight>
          <TitleSwap
            className={cx(
              "block text-sm",
              note?.whats_new ? "text-secondary" : "text-tertiary"
            )}
            identity={build.id}
            text={note?.whats_new || messages.asc_tf_what_to_test_empty()}
            textClassName="whitespace-pre-wrap"
          />
        </AscAutoHeight>
      </Part>
      {build.expired ? (
        <p className="m-0 text-sm text-tertiary">{messages.asc_tf_expired_note()}</p>
      ) : (
        <BuildGroups
          build={build}
          groups={data.beta_groups}
          onAdd={addGroup}
          onRemove={removeGroup}
        />
      )}
      <div className="flex min-h-6 items-center justify-between gap-md text-xs text-tertiary">
        <span className="flex min-w-0 flex-wrap gap-x-md tabular-nums">
          {uploaded ? (
            <span>{messages.asc_tf_uploaded({ date: uploaded })}</span>
          ) : null}
          {!build.expired && build.expires_in_days !== null ? (
            <span>{messages.asc_tf_expires({ count: build.expires_in_days })}</span>
          ) : null}
        </span>
        {build.expired ? null : (
          <AscTextAction className="-mr-sm text-utility-error-700" onPress={expire}>
            {messages.asc_tf_expire()}
          </AscTextAction>
        )}
      </div>
    </div>
  );
}

function BuildsSection({
  data,
  primaryLocale,
  acting,
  pending,
  ask,
  act,
}: {
  data: AscTestflight;
  primaryLocale: string;
  acting: string | null;
  pending: ReadonlySet<string>;
  ask: ReturnType<typeof useAscConfirm>["ask"];
  act: ReturnType<typeof useTestFlightAct>["act"];
}) {
  const messages = useCommaMessages();
  const [open, setOpen] = useState<string | null>(null);
  const [all, setAll] = useState(false);
  // Newest first; the expired ones after every build testers can still install.
  const sorted = data.builds.toSorted(
    (a, b) =>
      Number(a.expired) - Number(b.expired) ||
      (b.uploaded_date ?? "").localeCompare(a.uploaded_date ?? "")
  );
  const builds = all ? sorted : sorted.slice(0, FIRST_BUILDS);
  return (
    <AscSection
      action={
        sorted.length > FIRST_BUILDS ? (
          <AscTextAction className="text-secondary" onPress={() => setAll(!all)}>
            {all
              ? messages.asc_tf_show_fewer()
              : messages.asc_tf_show_all({ count: sorted.length })}
          </AscTextAction>
        ) : null
      }
      title={messages.asc_tf_builds()}
    >
      {builds.length === 0 ? (
        <AscNotice>{messages.asc_tf_no_builds_hint()}</AscNotice>
      ) : (
        <div className="comma-asc-card comma-asc-group flex flex-col overflow-hidden">
          {builds.map((build) => {
            const testing = buildTesting(build);
            const expanded = open === build.id;
            const busy = acting === build.id || pending.has(build.id);
            const soon =
              !build.expired &&
              build.expires_in_days !== null &&
              build.expires_in_days <= EXPIRY_WARNING_DAYS;
            const names = build.beta_groups.map((group) => group.name ?? "");
            return (
              <Collapse key={build.id} open={expanded}>
                <OpenRow
                  data={{ "data-build-row": build.id }}
                  dim={build.expired}
                  expanded={expanded}
                  onToggle={() => setOpen(expanded ? null : build.id)}
                  subtitle={
                    <>
                      {names.length ? (
                        names.map((name, index) => <AscTag key={index}>{name}</AscTag>)
                      ) : (
                        <span className="text-xs text-tertiary">
                          {messages.asc_tf_groups_none()}
                        </span>
                      )}
                      {soon ? (
                        <AscTag className="tabular-nums" tone="attention">
                          {messages.asc_tf_expires({ count: build.expires_in_days! })}
                        </AscTag>
                      ) : null}
                    </>
                  }
                  title={buildName(build)}
                  trailing={
                    <>
                      <AscState state={testing.state} />
                      <RowEnd busy={busy} label={messages.asc_tf_saving()} />
                    </>
                  }
                />
                <CollapseContent>
                  <BuildDetails
                    act={act}
                    ask={ask}
                    build={build}
                    data={data}
                    primaryLocale={primaryLocale}
                  />
                </CollapseContent>
              </Collapse>
            );
          })}
        </div>
      )}
    </AscSection>
  );
}

/** A limit typed in and kept when the field is left or Enter is pressed, if it is a number App Store Connect takes. */
function LimitField({
  group,
  onSave,
}: {
  group: AscBetaGroup;
  onSave: (limit: number) => void;
}) {
  const messages = useCommaMessages();
  const saved = String(group.public_link_limit ?? "");
  const [value, setValue] = useState(saved);
  useEffect(() => setValue(saved), [saved]);
  const commit = () => {
    const limit = Number(value);
    if (!Number.isInteger(limit) || limit < 1 || limit > 10_000) {
      setValue(saved);
      return;
    }
    if (String(limit) !== saved) onSave(limit);
  };
  return (
    <InputField
      aria-label={messages.asc_tf_limit_value()}
      fieldSize="sm"
      inputMode="numeric"
      onBlur={commit}
      onChange={(event) => setValue(event.target.value.replace(/\D/g, ""))}
      onKeyDown={(event) => {
        if (event.key === "Enter") (event.target as HTMLInputElement).blur();
      }}
      value={value}
      wrapperClassName="w-full"
    />
  );
}

function GroupDetails({
  group,
  data,
  act,
  ask,
  invite,
}: {
  group: AscBetaGroup;
  data: AscTestflight;
  act: ReturnType<typeof useTestFlightAct>["act"];
  ask: ReturnType<typeof useAscConfirm>["ask"];
  invite: (group: AscBetaGroup) => void;
}) {
  const messages = useCommaMessages();
  const members = data.beta_testers.filter((tester) =>
    tester.beta_group_ids.includes(group.id)
  );
  const unlisted = Math.max(0, group.tester_count - members.length);
  const update = (change: Record<string, unknown>) =>
    act(`group:${group.id}`, "groups", {
      action: "update",
      beta_group_id: group.id,
      ...change,
    });
  const remove = (tester: AscBetaTester) =>
    ask({
      title: messages.asc_tf_remove_title(),
      subject: {
        label: messages.asc_subject_tester(),
        value: personName(tester),
        detail: group.name ?? undefined,
      },
      description: messages.asc_tf_remove_desc(),
      confirmLabel: messages.asc_tf_remove_confirm(),
      destructive: true,
      view: "testflight",
      op: "testers",
      body: { action: "remove", tester_id: tester.id, beta_group_ids: [group.id] },
      done: messages.asc_tf_removed(),
    });
  return (
    <div className="flex flex-col gap-lg px-lg pb-lg pt-xs">
      {group.is_internal_group ? null : (
        <AscWell className="comma-asc-group flex flex-col px-md [--comma-asc-divider-inset:0px]">
          <div className="flex min-h-10 items-center justify-between gap-md text-sm text-primary">
            <span>{messages.asc_tf_public_link()}</span>
            <Toggle
              aria-label={messages.asc_tf_public_link()}
              checked={group.public_link_enabled}
              onChange={(event) =>
                update({ public_link_enabled: event.target.checked })
              }
              size="sm"
            />
          </div>
          {group.public_link_enabled ? (
            <>
              <div className="flex min-h-10 items-center justify-between gap-md text-sm text-primary">
                <span>{messages.asc_tf_limit()}</span>
                <Toggle
                  aria-label={messages.asc_tf_limit()}
                  checked={Boolean(group.public_link_limit_enabled)}
                  onChange={(event) =>
                    update({
                      public_link_limit_enabled: event.target.checked,
                      ...(event.target.checked && !group.public_link_limit
                        ? { public_link_limit: 100 }
                        : {}),
                    })
                  }
                  size="sm"
                />
              </div>
              {group.public_link_limit_enabled ? (
                <div className="flex min-h-10 items-center justify-between gap-md py-xs text-sm text-primary">
                  <span className="min-w-0 flex-1 truncate">
                    {messages.asc_tf_limit_value()}
                  </span>
                  <span className="flex w-24 shrink-0">
                    <LimitField
                      group={group}
                      onSave={(limit) => update({ public_link_limit: limit })}
                    />
                  </span>
                </div>
              ) : null}
            </>
          ) : null}
        </AscWell>
      )}
      <Part
        action={
          group.is_internal_group ? null : (
            <AscTextAction className="text-secondary" onPress={() => invite(group)}>
              <InviteIcon aria-hidden className="size-3.5" />
              {messages.asc_tf_invite_here()}
            </AscTextAction>
          )
        }
        label={messages.asc_tf_members()}
      >
        {members.length === 0 && unlisted === 0 ? (
          <p className="m-0 text-sm text-tertiary">{messages.asc_tf_members_empty()}</p>
        ) : (
          <div className="comma-asc-group flex flex-col [--comma-asc-divider-inset:0px]">
            {members.map((tester) => (
              <div
                className="group/row flex min-h-11 min-w-0 items-center gap-md py-sm"
                data-tester-row={tester.id}
                key={tester.id}
              >
                <div className="flex min-w-0 flex-1 flex-col gap-xxs">
                  <span className="truncate text-sm text-primary">
                    {personName(tester)}
                  </span>
                  {tester.first_name || tester.last_name ? (
                    <span className="truncate text-xs text-tertiary">
                      {tester.email}
                    </span>
                  ) : null}
                </div>
                <AscTrail>
                  <AscState state={tester.state} />
                  <span className="comma-asc-reveal flex size-4">
                    <Tooltip content={messages.asc_tf_remove_tester()}>
                      <AriaButton
                        aria-label={messages.asc_tf_remove_tester()}
                        className="relative flex size-4 before:absolute before:-inset-xs before:content-[''] items-center justify-center rounded-sm text-quaternary outline-none hover:text-primary focus-visible:shadow-focus-gray"
                        onPress={() => remove(tester)}
                      >
                        <XIcon className="size-4" />
                      </AriaButton>
                    </Tooltip>
                  </span>
                </AscTrail>
              </div>
            ))}
            {unlisted ? (
              <p className="m-0 py-sm text-xs text-quaternary tabular-nums">
                {messages.asc_tf_members_more({ count: unlisted })}
              </p>
            ) : null}
          </div>
        )}
        {group.is_internal_group ? (
          <p className="m-0 text-xs text-quaternary">
            {messages.asc_tf_internal_hint()}
          </p>
        ) : null}
      </Part>
    </div>
  );
}

function TestersSection({
  data,
  pending,
  act,
  ask,
}: {
  data: AscTestflight;
  pending: ReadonlySet<string>;
  act: ReturnType<typeof useTestFlightAct>["act"];
  ask: ReturnType<typeof useAscConfirm>["ask"];
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const [open, setOpen] = useState<string | null>(null);
  const external = data.beta_groups.filter((group) => !group.is_internal_group);
  const invite = (group?: AscBetaGroup) =>
    ask({
      title: group ? messages.asc_tf_invite_title() : messages.asc_tf_invite(),
      ...(group
        ? { subject: { label: messages.asc_subject_group(), value: group.name ?? "" } }
        : {}),
      description: messages.asc_tf_invite_desc(),
      confirmLabel: messages.asc_tf_invite_send(),
      ...(group
        ? {}
        : {
            choice: {
              label: messages.asc_tf_invite_group(),
              field: "beta_group_ids",
              items: external.map((g) => ({ id: g.id, label: g.name ?? "" })),
              initial:
                (external.find((g) => g.public_link_enabled) ?? external[0])?.id ?? "",
              list: true,
            },
          }),
      input: {
        label: messages.asc_tf_invite_email(),
        field: "email",
        type: "email",
        placeholder: messages.asc_tf_invite_placeholder(),
      },
      view: "testflight",
      op: "testers",
      body: group
        ? { action: "invite", beta_group_ids: [group.id] }
        : { action: "invite" },
      done: messages.asc_tf_invited(),
    });
  return (
    <AscSection
      action={
        external.length ? (
          <AscTextAction className="text-secondary" onPress={() => invite()}>
            <PlusSmallIcon aria-hidden className="-ml-xxs size-4" />
            {messages.asc_tf_invite()}
          </AscTextAction>
        ) : null
      }
      title={messages.asc_tf_testers()}
    >
      {data.beta_groups.length === 0 ? (
        <AscNotice>{messages.asc_tf_no_groups()}</AscNotice>
      ) : (
        <div className="comma-asc-card comma-asc-group flex flex-col overflow-hidden">
          {data.beta_groups.map((group) => {
            const expanded = open === group.id;
            return (
              <Collapse key={group.id} open={expanded}>
                <OpenRow
                  data={{ "data-group-row": group.id }}
                  expanded={expanded}
                  onToggle={() => setOpen(expanded ? null : group.id)}
                  subtitle={
                    <>
                      <AscTag>
                        {group.is_internal_group
                          ? messages.asc_tf_tag_internal()
                          : messages.asc_tf_tag_external()}
                      </AscTag>
                      {group.public_link_enabled && group.public_link ? (
                        <AscTag>{messages.asc_tf_tag_link()}</AscTag>
                      ) : null}
                    </>
                  }
                  title={group.name}
                  trailing={
                    <>
                      <span className="flex items-center gap-xs text-secondary">
                        <span className="sr-only">
                          {messages.asc_tf_people({ count: group.tester_count })}
                        </span>
                        <PeopleGroupIcon
                          aria-hidden
                          className="size-3.5 text-quaternary"
                        />
                        <TitleSwap
                          aria-hidden
                          className="tabular-nums"
                          identity={group.id}
                          text={new Intl.NumberFormat(locale).format(
                            group.tester_count
                          )}
                        />
                      </span>
                      <RowEnd
                        busy={pending.has(`group:${group.id}`)}
                        label={messages.asc_tf_saving()}
                      />
                    </>
                  }
                />
                <CollapseContent>
                  <GroupDetails
                    act={act}
                    ask={ask}
                    data={data}
                    group={group}
                    invite={invite}
                  />
                </CollapseContent>
              </Collapse>
            );
          })}
        </div>
      )}
    </AscSection>
  );
}

export function AscTestFlightView({
  data,
  status,
  workspace,
  acting,
}: {
  data: AscTestflight;
  status: AscStatus | undefined;
  workspace: string;
  /** What a change under way is about (a build's id), from the view's read. */
  acting: string | null;
}) {
  const { ask, dialog } = useAscConfirm(workspace);
  const { act, pending } = useTestFlightAct(workspace);
  const messages = useCommaMessages();
  const app =
    status?.apps.find((a) => a.id === status.default_app_id) ?? status?.apps[0];
  const primaryLocale = app?.primary_locale ?? "en-US";
  const links = data.beta_groups.filter(
    (group) => group.public_link_enabled && group.public_link
  );
  return (
    <div className="flex flex-col gap-3xl">
      {links.length ? (
        <AscSection title={messages.asc_tf_link()}>
          <div className="flex flex-col gap-sm">
            {links.map((group) => (
              <PublicLink group={group} key={group.id} />
            ))}
          </div>
        </AscSection>
      ) : null}
      <BuildsSection
        act={act}
        acting={acting}
        ask={ask}
        data={data}
        pending={pending}
        primaryLocale={primaryLocale}
      />
      <TestersSection act={act} ask={ask} data={data} pending={pending} />
      {dialog}
    </div>
  );
}
