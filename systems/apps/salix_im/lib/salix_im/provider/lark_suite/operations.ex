defmodule SalixIM.Provider.LarkSuite.Operations do
  @moduledoc """
  Single declarative source of truth for Feishu and Lark operation identity,
  member-connect eligibility, and personal IM isolation metadata.

  Both `SalixIM.Provider.OperationRegistry` (Feishu) and
  `SalixIM.Provider.Lark.Manual` (Lark), as well as `SalixIM.Provider.Feishu`
  and `SalixIM.Provider.Lark`, derive their `member_api_names`, `account`
  handling, and `personal_im` isolation gates from this module so the two
  regional providers cannot drift.
  """

  @type identity :: :app | :user | :both
  @type personal_im_mode :: false | :member_only | :always
  @type capability :: :core | String.t()

  @type metadata :: %{
          identity: identity(),
          personal_im: personal_im_mode(),
          capability: capability()
        }

  @default_metadata %{identity: :app, personal_im: false, capability: :core}

  @docs_read_ops ~w(
    fetch_doc list_doc_comments fetch_doc_media
    list_wiki_spaces list_wiki_nodes
    search_docs list_drive_files
    request_doc_access
  )

  @tables_read_ops ~w(
    get_base list_base_fields list_base_records
    get_sheet get_sheet_range
  )

  @meetings_read_ops ~w(
    get_minute list_minutes fetch_minute_media
    search_meetings get_meeting get_note
  )

  # Document, wiki, Base, spreadsheet, and Minutes reads that accept an
  # optional `account` to run as a signed-in person (or run as the member on
  # `<provider>-member`).
  @doc_and_data_reads ~w(
    fetch_doc list_doc_comments fetch_doc_media
    list_wiki_spaces list_wiki_nodes
    get_base list_base_fields list_base_records
    get_sheet get_sheet_range
    get_minute list_minutes fetch_minute_media
  )

  # Document content writes that accept an optional `account` (or run as the
  # member on `<provider>-member`).
  @doc_content_writes ~w(
    update_doc insert_doc_media
    add_doc_comment reply_doc_comment resolve_doc_comment
  )

  # Meeting and discovery operations handled by `LarkSuite.Meetings` (which
  # reads `account` itself).
  @meeting_reads ~w(
    list_accounts search_docs list_drive_files
    search_meetings get_meeting get_note
  )

  # Legacy CFT Swarm IM reads that already accepted `account` on bot connects
  # (preserving CFT Swarm lead/shared semantics on bot connects, while still
  # enforcing strict `personal_im` isolation on `<provider>-member`).
  @legacy_cft_im_reads ~w(
    get_chat_history get_thread_replies get_message read_message_link
  )

  # Newly opened personal IM reads that can run as bot when no `account` is
  # passed, or as the sole-owner requester (`personal_im: :always`) whenever
  # executed with a user token.
  @strict_personal_im_both_reads ~w(
    list_chats search_chats get_chat list_chat_members
    list_chat_files fetch_message_resource
    list_reactions list_pins
  )

  # Pure user-identity IM read operations (never run as the app/bot; always
  # strictly gated by `personal_im: :always`).
  @strict_personal_im_user_reads ~w(
    search_user_messages
  )

  # Pure user-identity non-IM operations.
  @user_only_non_im ~w(
    request_doc_access
  )

  @operations (for(
                 op <- @doc_and_data_reads ++ @doc_content_writes ++ @meeting_reads,
                 do: {op, %{identity: :both, personal_im: false}}
               ) ++
                 for(
                   op <- @legacy_cft_im_reads,
                   do: {op, %{identity: :both, personal_im: :member_only}}
                 ) ++
                 for(
                   op <- @strict_personal_im_both_reads,
                   do: {op, %{identity: :both, personal_im: :always}}
                 ) ++
                 for(
                   op <- @strict_personal_im_user_reads,
                   do: {op, %{identity: :user, personal_im: :always}}
                 ) ++
                 for(
                   op <- @user_only_non_im,
                   do: {op, %{identity: :user, personal_im: false}}
                 ))
              |> Enum.map(fn {op, meta} ->
                cap =
                  cond do
                    op == "list_accounts" ->
                      :core

                    op in @docs_read_ops ->
                      "docs_read"

                    op in @doc_content_writes ->
                      "docs_write"

                    op in @tables_read_ops ->
                      "tables_read"

                    op in @meetings_read_ops ->
                      "meetings_read"

                    op in (@legacy_cft_im_reads ++
                             @strict_personal_im_both_reads ++ @strict_personal_im_user_reads) ->
                      "im_read"

                    true ->
                      :core
                  end

                {op, Map.put(meta, :capability, cap)}
              end)
              |> Map.new()

  @member_operations @doc_and_data_reads ++
                       @meeting_reads ++
                       @doc_content_writes ++
                       @user_only_non_im ++
                       @legacy_cft_im_reads ++
                       @strict_personal_im_both_reads ++
                       @strict_personal_im_user_reads

  @personal_im_operations @legacy_cft_im_reads ++
                            @strict_personal_im_both_reads ++
                            @strict_personal_im_user_reads

  # Operations (excluding `LarkSuite.Meetings` operations which declare their
  # own `account` parameter) whose manual entry takes the read `account` param.
  @account_read_operations @doc_and_data_reads ++
                             (@legacy_cft_im_reads -- ["read_message_link"]) ++
                             @strict_personal_im_both_reads ++
                             @strict_personal_im_user_reads

  @account_write_operations @doc_content_writes

  @doc "Declarative metadata for a Feishu or Lark operation (prefixed or unprefixed)."
  @spec metadata(String.t(), String.t()) :: metadata()
  def metadata(provider, api) when provider in ["feishu", "lark"] and is_binary(api) do
    Map.get(@operations, strip_prefix(provider, api), @default_metadata)
  end

  def metadata(_provider, _api), do: @default_metadata

  @doc "Capability pack owning `api` (`:core` or a `ScopeCatalog.capabilities/0` string)."
  @spec capability(String.t(), String.t()) :: capability()
  def capability(provider, api), do: metadata(provider, api).capability

  @doc """
  Checks whether a `<provider>-member` operation is allowed under the Team
  Workspace's live organization capability policy.

  Enforced both for `member_only: true` connects AND when a bot connect targets
  the `<provider>-member` user account (via `params["account"]` or resolved
  account alias in `LarkSuite.Meetings`). Non-member bot app calls, non-member
  user accounts, `:core` operations (`list_accounts`), and Personal Workspaces
  are always allowed. Fails closed when the org policy is unavailable for a
  Team Workspace.
  """
  @spec check_member_capability(String.t(), map(), String.t(), map()) ::
          :ok | {:error, String.t()}
  def check_member_capability(provider, connect, api, params \\ %{})

  def check_member_capability(provider, %{"member_only" => true} = connect, api, _params)
      when provider in ["feishu", "lark"] do
    check_member_capability_for_group(provider, connect["group_id"], api)
  end

  def check_member_capability(provider, %{} = connect, api, params)
      when provider in ["feishu", "lark"] and is_map(params) do
    member_alias = "#{provider}-member"
    account = params |> Map.get("account") |> to_string() |> String.trim()

    if account == member_alias do
      check_member_capability_for_group(provider, connect["group_id"], api)
    else
      :ok
    end
  end

  def check_member_capability(_provider, _connect, _api, _params), do: :ok

  @doc """
  Checks whether `api` for a `<provider>-member` account in `group_id` is
  allowed by the Team Workspace's live organization capability policy.
  """
  @spec check_member_capability_for_group(String.t(), String.t() | nil, String.t()) ::
          :ok | {:error, String.t()}
  def check_member_capability_for_group(provider, group_id, api)
      when provider in ["feishu", "lark"] do
    case capability(provider, api) do
      :core ->
        :ok

      cap when is_binary(cap) ->
        case SalixStore.OAuth.LarkSuite.OrgPolicy.for_group(group_id) do
          {:ok, :not_team} ->
            :ok

          {:ok, {:team, policy}} ->
            if SalixStore.OAuth.LarkSuite.OrgPolicy.capability_disabled?(policy, cap) do
              {:error,
               "organization policy disables #{cap} for #{provider} member operations (#{api})"}
            else
              :ok
            end

          {:error, :org_policy_unavailable} ->
            {:error,
             "organization member IM policy is currently unavailable; #{api} refused fail-closed"}
        end
    end
  end

  def check_member_capability_for_group(_provider, _group_id, _api), do: :ok

  @doc """
  Whether executing `api` on `connect` with a user token must enforce strict
  sole-owner `personal_im` isolation (`IMUserAccounts`).

  The 4 legacy CFT IM reads (`get_chat_history`, `get_thread_replies`,
  `get_message`, `read_message_link`) enforce `personal_im` on `member_only`
  connects while preserving existing CFT Swarm behavior on bot connects.
  The 9 newly opened personal IM reads always enforce `personal_im` when run
  as a user.
  """
  @spec personal_im?(String.t(), String.t(), map()) :: boolean()
  def personal_im?(provider, api, connect) when is_map(connect) do
    case metadata(provider, api).personal_im do
      :always -> true
      :member_only -> connect["member_only"] == true
      false -> false
    end
  end

  def personal_im?(_provider, _api, _connect), do: false

  @doc "Prefixed operation names eligible for `<provider>-member`."
  @spec member_api_names(String.t()) :: [String.t()]
  def member_api_names(provider) when provider in ["feishu", "lark"],
    do: Enum.map(@member_operations, &(provider <> "." <> &1))

  def member_api_names(_provider), do: []

  @doc "Prefixed personal IM operation names (all 13 IM read operations)."
  @spec personal_im_api_names(String.t()) :: [String.t()]
  def personal_im_api_names(provider) when provider in ["feishu", "lark"],
    do: Enum.map(@personal_im_operations, &(provider <> "." <> &1))

  def personal_im_api_names(_provider), do: []

  @doc "Prefixed read operations (outside Meetings) that accept an `account` parameter."
  @spec account_read_api_names(String.t()) :: [String.t()]
  def account_read_api_names(provider) when provider in ["feishu", "lark"],
    do: Enum.map(@account_read_operations, &(provider <> "." <> &1))

  def account_read_api_names(_provider), do: []

  @doc "Prefixed write operations that accept an `account` parameter."
  @spec account_write_api_names(String.t()) :: [String.t()]
  def account_write_api_names(provider) when provider in ["feishu", "lark"],
    do: Enum.map(@account_write_operations, &(provider <> "." <> &1))

  def account_write_api_names(_provider), do: []

  @doc "All prefixed non-meeting operations that accept an `account` parameter."
  @spec account_api_names(String.t()) :: [String.t()]
  def account_api_names(provider) when provider in ["feishu", "lark"],
    do: account_read_api_names(provider) ++ account_write_api_names(provider)

  def account_api_names(_provider), do: []

  defp strip_prefix(provider, api) do
    prefix = provider <> "."

    case String.split_at(api, byte_size(prefix)) do
      {^prefix, op} -> op
      _ -> api
    end
  end
end
