import {
  coreErrorMessage,
  requestFailure,
  type RequestFailure,
} from "@comma/core/request-failure";
/* oxlint-disable jsx-a11y/no-autofocus -- Search is the picker's primary keyboard interaction when it opens. */
import type { CodingRepo } from "@comma/core/contract";
import { useCall } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { Button } from "@comma/ui/components/Button";
import {
  ChevronDownSmallIcon,
  GithubBrandIcon,
  GlobeIcon,
  LoadingCircleIcon,
  PeopleCircleIcon,
  PeopleGroupIcon,
  SearchIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  menuFilterFieldClasses,
  menuSurfaceClasses,
} from "@comma/ui/components/menu";
import { ScrollArea, ScrollAreaLoadMore } from "@comma/ui/components/scroll-area";
import { cx, isImeKeyEvent } from "@comma/ui/components/utils";
import { spacing } from "@comma/ui/tokens";
import {
  useCallback,
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent,
} from "react";
import {
  Button as AriaButton,
  Dialog as AriaDialog,
  DialogTrigger,
} from "react-aria-components";
import { useAvatarUrl } from "../../useProfileAvatarUrl";
import { SelectField, SelectFieldTrigger } from "./SelectField";

/** Unique stable identifier for a GitHub repository (`owner/name`). */
export const codingRepoKey = (repo: CodingRepo) => `${repo.owner}/${repo.name}`;

const ALL_OWNERS = "__all__";
const SEARCH_DEBOUNCE_MS = 300;

interface RepoOwnerOption {
  login: string;
  /** `null` when derived only from loaded repositories rather than `coding.repoOwners`. */
  kind: "user" | "organization" | null;
  /** Their GitHub avatar, read through the core as a `link-preview-avatar` file; `null` without one. */
  avatarRef: string | null;
}

export interface CodingRepoPickerProps {
  workspace: string;
  /** Recently pushed repositories from `coding.repos`, or `null` while page 1 loads. */
  repos: CodingRepo[] | null;
  hasMoreRepos: boolean;
  loadingMoreRepos: boolean;
  loadMoreReposFailed: boolean;
  onLoadMoreRepos: () => void;
  value: CodingRepo | undefined;
  onChange: (repo: CodingRepo) => void;
  disabled?: boolean;
  loading?: boolean;
  triggerClassName?: string;
  /** A labelled form field instead of a chip, as on the chat's New task card. */
  field?: boolean;
}

// The account's or organization's real avatar. The page loads nothing from GitHub's avatar host (the desktop's
// content policy refuses it): the core reads the image by the reference the server signed. Without one, or until
// it is read, the glyph of the owner's kind stands in. The trigger keys it by owner, so one owner's avatar never
// stands beside another's login while the next is read.
function OwnerGlyph({ owner }: { owner: RepoOwnerOption | null }) {
  const [brokenUrl, setBrokenUrl] = useState<string | null>(null);
  const avatarUrl = useAvatarUrl(
    owner?.avatarRef
      ? { source: "link-preview-avatar", ref: owner.avatarRef }
      : undefined
  );
  const broken = avatarUrl !== undefined && brokenUrl === avatarUrl;

  if (!owner) {
    return <GlobeIcon className="size-4 shrink-0 text-tertiary" />;
  }
  if (avatarUrl && !broken) {
    return (
      <img
        alt=""
        aria-hidden="true"
        className={cx(
          "size-4 shrink-0 border-[length:var(--border-width-0-5)] border-primary object-cover",
          owner.kind === "user" ? "rounded-full" : "rounded-xs"
        )}
        onError={() => setBrokenUrl(avatarUrl)}
        src={avatarUrl}
      />
    );
  }
  return owner.kind === "user" ? (
    <PeopleCircleIcon className="size-4 shrink-0 text-tertiary" />
  ) : (
    <PeopleGroupIcon className="size-4 shrink-0 text-tertiary" />
  );
}

function dedupeRepos(list: readonly CodingRepo[]): CodingRepo[] {
  const seen = new Set<string>();
  const out: CodingRepo[] = [];
  for (const item of list) {
    const key = codingRepoKey(item).toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(item);
  }
  return out;
}

/**
 * Searchable GitHub repository picker for New Task coding sessions:
 * - Top search input filters loaded repositories immediately in "All" mode, and runs
 *   server-side `coding.repoSearch` (debounced) when a specific organization or account is chosen.
 * - Organization selector defaults to "All", populated from `coding.repoOwners` merged with
 *   any owners already present in `repos`.
 */
export function CodingRepoPicker({
  workspace,
  repos,
  hasMoreRepos,
  loadingMoreRepos,
  loadMoreReposFailed,
  onLoadMoreRepos,
  value,
  onChange,
  disabled = false,
  loading = false,
  triggerClassName,
  field = false,
}: CodingRepoPickerProps) {
  const labelId = useId();
  const call = useCall();
  const locale = useCommaLocale();
  const messages = useCommaMessages();

  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [selectedOwnerLogin, setSelectedOwnerLogin] = useState<string | null>(null);

  // Owners from `coding.repoOwners`, loaded once when the picker opens for a workspace.
  const [remoteOwners, setRemoteOwners] = useState<RepoOwnerOption[]>([]);
  const [ownersLoadedFor, setOwnersLoadedFor] = useState<string | null>(null);
  const [ownersPage, setOwnersPage] = useState(0);
  const [moreOwners, setMoreOwners] = useState(false);
  const [ownersLoadingMore, setOwnersLoadingMore] = useState(false);
  const [ownersLoadMoreFailed, setOwnersLoadMoreFailed] = useState(false);

  // Server-side repository search state for a chosen owner (`coding.repoSearch`).
  const [orgRepos, setOrgRepos] = useState<CodingRepo[]>([]);
  const [orgPage, setOrgPage] = useState(0);
  const [orgHasMore, setOrgHasMore] = useState(false);
  const [orgLimited, setOrgLimited] = useState(false);
  const [orgLoading, setOrgLoading] = useState(false);
  const [orgLoaded, setOrgLoaded] = useState(false);
  const [orgLoadingMore, setOrgLoadingMore] = useState(false);
  const [orgLoadMoreFailed, setOrgLoadMoreFailed] = useState(false);
  const [orgError, setOrgError] = useState<RequestFailure | null>(null);
  const [orgFallbackLocal, setOrgFallbackLocal] = useState(false);
  const [retryCounter, setRetryCounter] = useState(0);

  const searchGenRef = useRef(0);
  const listContainerRef = useRef<HTMLDivElement>(null);

  // Reset cached owners when switching workspace.
  useEffect(() => {
    setRemoteOwners([]);
    setOwnersLoadedFor(null);
    setOwnersPage(0);
    setMoreOwners(false);
    setOwnersLoadingMore(false);
    setOwnersLoadMoreFailed(false);
    setSelectedOwnerLogin(null);
    setQuery("");
  }, [workspace]);

  // Fetch page 1 of owners the first time the picker opens.
  useEffect(() => {
    if (!open || ownersLoadedFor === workspace) return undefined;
    let live = true;
    call("coding.repoOwners", { workspaceId: workspace, page: 1 }).then(
      (answer) => {
        if (!live) return;
        setOwnersLoadedFor(workspace);
        if (answer && Array.isArray(answer.owners)) {
          setRemoteOwners(
            answer.owners.map((owner) => ({
              login: owner.login,
              kind: owner.kind,
              avatarRef: owner.avatarRef ?? null,
            }))
          );
          setOwnersPage(1);
          setMoreOwners(answer.hasMore === true);
        }
      },
      () => {
        if (!live) return;
        // Owners still populate from `repos` even if `coding.repoOwners` fails.
        setOwnersLoadedFor(workspace);
      }
    );
    return () => {
      live = false;
    };
  }, [call, open, ownersLoadedFor, workspace]);

  const loadMoreOwners = useCallback(() => {
    if (!moreOwners || ownersLoadingMore) return;
    const nextPage = ownersPage + 1;
    setOwnersLoadingMore(true);
    setOwnersLoadMoreFailed(false);
    call("coding.repoOwners", { workspaceId: workspace, page: nextPage }).then(
      (answer) => {
        setOwnersLoadingMore(false);
        if (!answer || !Array.isArray(answer.owners)) {
          setMoreOwners(false);
          return;
        }
        setRemoteOwners((prev) => {
          const seen = new Set(prev.map((o) => o.login.toLowerCase()));
          const merged = [...prev];
          for (const owner of answer.owners) {
            const key = owner.login.toLowerCase();
            if (seen.has(key)) continue;
            seen.add(key);
            merged.push({
              login: owner.login,
              kind: owner.kind,
              avatarRef: owner.avatarRef ?? null,
            });
          }
          return merged;
        });
        setOwnersPage(nextPage);
        setMoreOwners(answer.hasMore === true);
      },
      () => {
        setOwnersLoadingMore(false);
        setOwnersLoadMoreFailed(true);
      }
    );
  }, [call, moreOwners, ownersLoadingMore, ownersPage, workspace]);

  // Merge owners from `coding.repoOwners` with any additional owners present in `repos` or `value`.
  const ownerOptions = useMemo<RepoOwnerOption[]>(() => {
    const seen = new Set<string>();
    const list: RepoOwnerOption[] = [];
    for (const owner of remoteOwners) {
      const key = owner.login.toLowerCase();
      if (seen.has(key)) continue;
      seen.add(key);
      list.push(owner);
    }
    const localSources = value ? [value, ...(repos ?? [])] : (repos ?? []);
    for (const repo of localSources) {
      const key = repo.owner.toLowerCase();
      if (seen.has(key)) continue;
      seen.add(key);
      list.push({ login: repo.owner, kind: null, avatarRef: null });
    }
    return list;
  }, [remoteOwners, repos, value]);

  const selectedOwner = useMemo(
    () =>
      selectedOwnerLogin
        ? (ownerOptions.find(
            (owner) => owner.login.toLowerCase() === selectedOwnerLogin.toLowerCase()
          ) ?? null)
        : null,
    [ownerOptions, selectedOwnerLogin]
  );

  // Server-side search when a specific remote owner is selected.
  const trimmedQuery = query.trim();
  const remoteOwnerLogin = selectedOwner?.kind ? selectedOwner.login : null;
  const remoteOwnerKind = selectedOwner?.kind ?? null;

  useEffect(() => {
    const gen = ++searchGenRef.current;
    if (!open || !remoteOwnerLogin || !remoteOwnerKind) {
      setOrgRepos([]);
      setOrgPage(0);
      setOrgHasMore(false);
      setOrgLimited(false);
      setOrgLoading(false);
      setOrgLoaded(false);
      setOrgLoadingMore(false);
      setOrgLoadMoreFailed(false);
      setOrgError(null);
      setOrgFallbackLocal(false);
      return undefined;
    }

    let live = true;
    setOrgRepos([]);
    setOrgPage(0);
    setOrgHasMore(false);
    setOrgLimited(false);
    setOrgLoading(true);
    setOrgLoaded(false);
    setOrgLoadingMore(false);
    setOrgLoadMoreFailed(false);
    setOrgError(null);
    setOrgFallbackLocal(false);

    const runSearch = () => {
      call("coding.repoSearch", {
        workspaceId: workspace,
        owner: remoteOwnerLogin,
        kind: remoteOwnerKind,
        query: trimmedQuery,
        page: 1,
      }).then(
        (answer) => {
          if (!live || searchGenRef.current !== gen) return;
          setOrgLoading(false);
          if (!answer || !Array.isArray(answer.repos)) {
            setOrgFallbackLocal(true);
            setOrgLoaded(true);
            return;
          }
          setOrgRepos(dedupeRepos(answer.repos));
          setOrgPage(1);
          setOrgHasMore(answer.hasMore === true);
          setOrgLimited(answer.limited === true);
          setOrgLoaded(true);
        },
        (failure: unknown) => {
          if (!live || searchGenRef.current !== gen) return;
          setOrgLoading(false);
          setOrgError(requestFailure(failure));
        }
      );
    };

    if (trimmedQuery === "") {
      runSearch();
      return () => {
        live = false;
        searchGenRef.current += 1;
      };
    }

    const cancel = uiClock.after(SEARCH_DEBOUNCE_MS, runSearch);
    return () => {
      live = false;
      cancel();
      searchGenRef.current += 1;
    };
  }, [
    call,
    open,
    remoteOwnerKind,
    remoteOwnerLogin,
    retryCounter,
    trimmedQuery,
    workspace,
  ]);

  const loadMoreOrgRepos = useCallback(() => {
    if (!remoteOwnerLogin || !remoteOwnerKind || !orgHasMore || orgLoadingMore) return;
    const gen = searchGenRef.current;
    const nextPage = orgPage + 1;
    setOrgLoadingMore(true);
    setOrgLoadMoreFailed(false);
    call("coding.repoSearch", {
      workspaceId: workspace,
      owner: remoteOwnerLogin,
      kind: remoteOwnerKind,
      query: trimmedQuery,
      page: nextPage,
    }).then(
      (answer) => {
        if (searchGenRef.current !== gen) return;
        setOrgLoadingMore(false);
        if (!answer || !Array.isArray(answer.repos)) {
          setOrgHasMore(false);
          return;
        }
        setOrgRepos((prev) => dedupeRepos([...prev, ...answer.repos]));
        setOrgPage(nextPage);
        setOrgHasMore(answer.hasMore === true);
        setOrgLimited(answer.limited === true);
      },
      () => {
        if (searchGenRef.current !== gen) return;
        setOrgLoadingMore(false);
        setOrgLoadMoreFailed(true);
      }
    );
  }, [
    call,
    orgHasMore,
    orgLoadingMore,
    orgPage,
    remoteOwnerKind,
    remoteOwnerLogin,
    trimmedQuery,
    workspace,
  ]);

  const usingRemoteSearch = Boolean(
    remoteOwnerLogin && remoteOwnerKind && !orgFallbackLocal
  );

  const normalizedQuery = trimmedQuery.toLocaleLowerCase(locale);
  const visibleRepos = useMemo<CodingRepo[]>(() => {
    if (usingRemoteSearch) {
      return orgRepos;
    }
    const base = dedupeRepos(value ? [value, ...(repos ?? [])] : (repos ?? []));
    const ownerFiltered = selectedOwner
      ? base.filter(
          (item) => item.owner.toLowerCase() === selectedOwner.login.toLowerCase()
        )
      : base;
    if (!normalizedQuery) return ownerFiltered;
    return ownerFiltered.filter((item) =>
      codingRepoKey(item).toLocaleLowerCase(locale).includes(normalizedQuery)
    );
  }, [
    locale,
    normalizedQuery,
    orgRepos,
    repos,
    selectedOwner,
    usingRemoteSearch,
    value,
  ]);

  const handleOpenChange = (next: boolean) => {
    setOpen(next);
    if (!next) {
      setQuery("");
      setSelectedOwnerLogin(null);
    }
  };

  const handleSearchKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "ArrowDown") {
      const firstItem = listContainerRef.current?.querySelector<HTMLElement>(
        '[role="menuitemradio"]'
      );
      if (firstItem) {
        event.preventDefault();
        firstItem.focus();
      }
      return;
    }
    if (
      event.key === "Enter" &&
      !isImeKeyEvent(event) &&
      visibleRepos.length === 1 &&
      !orgLoading
    ) {
      event.preventDefault();
      onChange(visibleRepos[0]!);
      handleOpenChange(false);
    }
  };

  const label =
    repos?.length === 0 && !value
      ? messages.coding_repo_none()
      : messages.coding_repo();
  const searchPlaceholder = selectedOwner
    ? messages.coding_repo_search_in_org({ organization: selectedOwner.login })
    : messages.coding_repo_search_placeholder();
  const isDisabled = disabled || (repos !== null && repos.length === 0 && !value);

  const showInitialLoading = usingRemoteSearch && orgLoading && !orgLoaded;
  const showError = usingRemoteSearch && orgError !== null && !orgLoading;
  const showEmpty = !showInitialLoading && !showError && visibleRepos.length === 0;

  const triggerLeading =
    loading && !value ? (
      <LoadingCircleIcon className="animate-spin" />
    ) : (
      <GithubBrandIcon className="size-4" />
    );
  const picker = (
    <DialogTrigger isOpen={open} onOpenChange={handleOpenChange}>
      {field ? (
        <SelectFieldTrigger
          isDisabled={isDisabled}
          labelId={labelId}
          leading={triggerLeading}
        >
          {value ? codingRepoKey(value) : label}
        </SelectFieldTrigger>
      ) : (
        <Button
          aria-label={label}
          {...(triggerClassName ? { className: triggerClassName } : {})}
          hierarchy="secondary-gray"
          iconLeading={triggerLeading}
          isDisabled={isDisabled}
          size="small"
        >
          {value ? codingRepoKey(value) : label}
        </Button>
      )}
      {/* Keep the panel anchored below its trigger so filtering never flips it across the chip. */}
      <MenuPopover offset={spacing.xs} placement="bottom start" shouldFlip={false}>
        <AriaDialog
          aria-label={label}
          className={cx(
            menuSurfaceClasses,
            "flex max-h-[inherit] w-80 max-w-[calc(100vw-(var(--spacing-lg)*2))] min-w-0 flex-col overflow-hidden bg-popup-secondary p-0 shadow-2xl"
          )}
          data-testid="coding-repo-picker"
        >
          <InputField
            aria-label={searchPlaceholder}
            autoComplete="off"
            autoFocus
            className="w-full"
            fieldSize="sm"
            flat
            leadingIcon={<SearchIcon className="size-4" />}
            onChange={(event) => setQuery(event.target.value)}
            onKeyDown={handleSearchKeyDown}
            placeholder={searchPlaceholder}
            spellCheck={false}
            suppressFocusRing
            trailingIcon={
              query !== "" ? (
                <button
                  aria-label={messages.coding_repo_search_clear()}
                  className="pointer-events-auto flex size-5 cursor-pointer items-center justify-center rounded-xs text-quaternary transition-colors hover:bg-quaternary hover:text-primary"
                  onClick={() => setQuery("")}
                  onMouseDown={(event) => event.preventDefault()}
                  type="button"
                >
                  <XIcon className="size-3.5" />
                </button>
              ) : undefined
            }
            value={query}
            wrapperClassName={menuFilterFieldClasses}
          />
          <div
            className="flex items-center justify-between gap-sm border-b-[length:var(--border-width-0-5)] border-primary px-md py-xs"
            data-testid="coding-repo-org-bar"
          >
            <span className="shrink-0 text-xs font-medium text-tertiary">
              {messages.coding_repo_organization()}
            </span>
            <MenuTrigger>
              <AriaButton
                aria-label={messages.coding_repo_organization()}
                className="flex h-7 max-w-[12.5rem] min-w-0 cursor-pointer items-center gap-xs rounded-sm ps-sm pe-xs text-xs font-medium text-primary outline-none transition-colors hover:bg-quaternary data-[focus-visible]:shadow-focus-gray data-[pressed]:bg-quaternary"
                data-testid="coding-repo-org-trigger"
              >
                <OwnerGlyph key={selectedOwner?.login} owner={selectedOwner} />
                <span className="min-w-0 truncate">
                  {selectedOwner
                    ? selectedOwner.login
                    : messages.coding_repo_organization_all()}
                </span>
                <ChevronDownSmallIcon className="size-4 shrink-0 text-quaternary" />
              </AriaButton>
              <MenuPopover
                offset={spacing.xs}
                placement="bottom end"
                shouldFlip={false}
              >
                <div
                  className={cx(
                    menuSurfaceClasses,
                    "flex max-h-[inherit] min-w-44 max-w-64 flex-col overflow-hidden bg-popup-secondary p-0 shadow-2xl"
                  )}
                  data-testid="coding-repo-org-menu"
                >
                  <ScrollArea
                    className="flex min-h-0 flex-1 flex-col"
                    contentClassName="px-sm py-xs"
                    edgeEffect="mask"
                    viewportClassName="max-h-44 min-h-0 flex-1"
                    viewportProps={{ tabIndex: -1 }}
                  >
                    <Menu
                      aria-label={messages.coding_repo_organization()}
                      className="flex min-w-0 flex-col gap-xxs"
                      disallowEmptySelection
                      onSelectionChange={(keys) => {
                        if (keys === "all") return;
                        const [key] = Array.from(keys);
                        if (key === undefined) return;
                        const next = String(key);
                        setSelectedOwnerLogin(next === ALL_OWNERS ? null : next);
                      }}
                      selectedKeys={[selectedOwner?.login ?? ALL_OWNERS]}
                      selectionMode="single"
                      variant="embedded"
                    >
                      <MenuItem
                        activeClassName="bg-secondary-hover"
                        contentClassName="h-8"
                        gutter="none"
                        icon={<OwnerGlyph owner={null} />}
                        id={ALL_OWNERS}
                        selectionIndicator="check"
                        textValue={messages.coding_repo_organization_all()}
                      >
                        <span className="text-primary">
                          {messages.coding_repo_organization_all()}
                        </span>
                      </MenuItem>
                      {ownerOptions.length > 0 ? (
                        <MenuSeparator className="-mx-sm" />
                      ) : null}
                      {ownerOptions.map((owner) => (
                        <MenuItem
                          activeClassName="bg-secondary-hover"
                          contentClassName="h-8"
                          gutter="none"
                          icon={<OwnerGlyph owner={owner} />}
                          id={owner.login}
                          key={owner.login}
                          selectionIndicator="check"
                          textValue={owner.login}
                        >
                          <span className="text-primary">{owner.login}</span>
                        </MenuItem>
                      ))}
                    </Menu>
                    <ScrollAreaLoadMore
                      failed={ownersLoadMoreFailed}
                      hasMore={moreOwners}
                      loading={ownersLoadingMore}
                      onLoadMore={loadMoreOwners}
                    />
                  </ScrollArea>
                </div>
              </MenuPopover>
            </MenuTrigger>
          </div>
          <div className="flex min-h-0 flex-1 flex-col" ref={listContainerRef}>
            {showInitialLoading ? (
              <output className="flex items-center justify-center gap-xs px-lg py-xl text-sm text-tertiary">
                <LoadingCircleIcon className="size-4 animate-spin" />
                <span>{messages.common_loading()}</span>
              </output>
            ) : showError ? (
              <div
                className="flex flex-col items-center gap-xs px-lg py-lg text-center text-sm text-tertiary"
                role="alert"
              >
                <p className="m-0">
                  {coreErrorMessage(orgError, messages.repo_snapshot_repos_failed)}
                </p>
                <Button
                  hierarchy="link-gray"
                  onPress={() => setRetryCounter((n) => n + 1)}
                  size="small"
                >
                  {messages.common_retry()}
                </Button>
              </div>
            ) : showEmpty ? (
              <p className="m-0 px-lg py-xl text-center text-sm text-disabled">
                {trimmedQuery !== ""
                  ? messages.coding_repo_search_empty()
                  : messages.coding_repo_none()}
              </p>
            ) : (
              <ScrollArea
                className="flex min-h-0 flex-1 flex-col"
                contentClassName="px-sm py-xs"
                edgeEffect="mask"
                viewportClassName="max-h-44 min-h-0 flex-1"
                viewportProps={{ tabIndex: -1 }}
              >
                <Menu
                  aria-label={label}
                  className="flex min-w-0 flex-col gap-xxs"
                  onSelectionChange={(keys) => {
                    if (keys === "all") return;
                    const [key] = Array.from(keys);
                    if (key === undefined) {
                      handleOpenChange(false);
                      return;
                    }
                    const picked = visibleRepos.find(
                      (item) => codingRepoKey(item) === String(key)
                    );
                    if (picked) {
                      onChange(picked);
                      handleOpenChange(false);
                    }
                  }}
                  selectedKeys={value ? [codingRepoKey(value)] : []}
                  selectionMode="single"
                  variant="embedded"
                >
                  {visibleRepos.map((item) => {
                    const key = codingRepoKey(item);
                    return (
                      <MenuItem
                        activeClassName="bg-secondary-hover"
                        contentClassName="h-8"
                        gutter="none"
                        icon={<GithubBrandIcon className="size-4" />}
                        id={key}
                        key={key}
                        selectionIndicator="check"
                        textValue={key}
                      >
                        <span className="text-primary">{key}</span>
                      </MenuItem>
                    );
                  })}
                </Menu>
                {usingRemoteSearch ? (
                  <>
                    <ScrollAreaLoadMore
                      failed={orgLoadMoreFailed}
                      hasMore={orgHasMore}
                      loading={orgLoadingMore}
                      onLoadMore={loadMoreOrgRepos}
                    />
                    {orgLimited ? (
                      <p className="m-0 px-md py-xs text-center text-xs text-tertiary">
                        {messages.coding_repo_search_limited()}
                      </p>
                    ) : null}
                  </>
                ) : (
                  <ScrollAreaLoadMore
                    failed={loadMoreReposFailed}
                    hasMore={normalizedQuery === "" && hasMoreRepos}
                    loading={loadingMoreRepos}
                    onLoadMore={onLoadMoreRepos}
                  />
                )}
              </ScrollArea>
            )}
          </div>
        </AriaDialog>
      </MenuPopover>
    </DialogTrigger>
  );
  return field ? (
    <SelectField label={messages.coding_repo()} labelId={labelId}>
      {picker}
    </SelectField>
  ) : (
    <span className="inline-flex shrink-0">{picker}</span>
  );
}
