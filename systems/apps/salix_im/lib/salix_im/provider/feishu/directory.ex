defmodule SalixIM.Provider.Feishu.Directory do
  @moduledoc """
  Finds people by name in the app's Feishu Contacts data range.

  A tenant app cannot use Feishu's keyword user search. `lookup/4` first
  matches the stored copy of the data range (`DirectorySnapshot`), which
  needs no directory request; a person added after its last sync is not in
  it, so when nobody there matches, `lookup/4` reads the directory itself:
  the data range roots (`/contact/v3/scopes`), every department under them
  (`fetch_child=true`), and each department's direct members
  (`find_by_department`). It matches name, English name, nickname, email and
  employee number, and names each person's departments. The members of up
  to 8 departments are read at once, and their people are taken in the
  data range's order, so the answer does not depend on which read ends
  first. One search makes at most 120 directory requests and stops when it
  has `limit` people; the result says whether it read the whole data range.
  When several people match, or the search stopped early, the result asks
  the Agent to confirm with the requester which person is meant.

  `list/2` reads the same data range for everyone in it, a bounded part per
  call: at most 120 directory requests, whole departments only (a
  department's members are read in one call or not at all). While the range
  is not finished it answers `continue_from`, the position of the next
  department in the walk's order (data range root, then the department's
  place in that root's listing) with the ids found there, so a later call
  goes on from it and reads no finished department again. A position whose
  ids no longer match means the range changed: the call says to start again.
  """

  alias SalixIM.Provider.LarkSuite.Directory

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @doc """
  Finds the unique `open_id` in the app's Contacts data range whose `email`
  or `enterprise_email` equals `email` (case-insensitive).
  """
  @spec find_open_id_by_email(map(), String.t()) :: {:ok, String.t()} | :none
  def find_open_id_by_email(connect, email),
    do: Directory.find_open_id_by_email(connect, email, @region)

  @doc """
  The answer of `feishu.lookup_users`: the people the bot has seen that match
  `query` (`observed`), then the matches from the directory: from its stored
  copy when anyone there matches, else from a walk of the directory. A blank
  query reads no directory. A missing or old stored copy is synced again in
  the background (`DirectorySnapshot.refresh_if_due/2`).
  """
  @spec lookup(map(), [map()], term(), term()) :: map()
  def lookup(connect, observed, query, limit),
    do: Directory.lookup(connect, observed, query, limit, @region)

  @doc """
  The answer of `feishu.list_directory_users`: everyone in the app's Contacts
  data range, from the start or from the `continue_from` an earlier call
  answered. `{:error, reason}` when the data range roots cannot be read or
  `continue_from` is not valid here.
  """
  @spec list(map(), term()) :: {:ok, map()} | {:error, String.t()}
  def list(connect, continue_from), do: Directory.list(connect, continue_from, @region)

  @doc """
  True for a `list/2` error that means a walk must start again from the
  beginning: the data range changed, or the position is not valid.
  """
  @spec restart?(term()) :: boolean()
  def restart?(arg1), do: Directory.restart?(arg1, @region)

  @doc "Departments visible in the connect's Contacts data range."
  @spec list_departments(map()) :: {:ok, map()} | {:error, String.t()}
  def list_departments(connect), do: Directory.list_departments(connect, @region)

  @doc "Deduplicated sorted open_ids of members in the given department rules."
  @spec department_member_open_ids(map(), [map()]) :: {:ok, [String.t()]} | {:error, String.t()}
  def department_member_open_ids(connect, rules),
    do: Directory.department_member_open_ids(connect, rules, @region)
end
