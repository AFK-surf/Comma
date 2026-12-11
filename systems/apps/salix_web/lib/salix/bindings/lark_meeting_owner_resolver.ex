defmodule Salix.Bindings.LarkMeetingOwnerResolver do
  @moduledoc """
  Finds the Lark person an action-item owner names, for a meeting a person
  started from Lark.

  In a group, the name must match exactly one member of the chat, read from
  the whole member list within a bound of pages. In a private chat, only the
  person who started the meeting can match. Anything else stays unresolved.
  """

  require Logger

  alias Salix.Bindings.LarkSuiteMeetingMembers

  import LarkSuiteMeetingMembers,
    only: [error_class: 1, trim: 1, trusted_user_id: 1, valid_open_id?: 1]

  @max_pages 8
  @page_size 50
  @default_deadline_ms 10_000

  @type resolution :: %{optional(non_neg_integer()) => map()}

  @doc false
  @spec resolve(map(), [term()], keyword()) :: {:ok, resolution()} | {:error, term()}
  def resolve(state, action_items, opts \\ [])

  def resolve(state, action_items, opts) when is_map(state) and is_list(action_items) do
    case resolve_with_roster(state, action_items, opts) do
      {:ok, %{mapping: mapping}} -> {:ok, mapping}
      {:error, _reason} = error -> error
    end
  end

  def resolve(_state, _action_items, _opts), do: {:ok, %{}}

  @doc false
  @spec resolve_with_roster(map(), [term()], keyword()) ::
          {:ok,
           %{
             mapping: resolution(),
             roster: [map()],
             blocked_owner_indices: [non_neg_integer()]
           }}
          | {:error, term()}
  def resolve_with_roster(state, action_items, opts \\ [])

  def resolve_with_roster(state, action_items, opts)
      when is_map(state) and is_list(action_items) do
    deadline_ms = Keyword.get(opts, :deadline_ms, @default_deadline_ms)

    result =
      run_with_deadline(
        fn ->
          with {:ok, connect} <- connect(state, opts),
               :ok <- validate_bot_identity(state, connect),
               {:ok, members} <- members(state, connect, opts) do
            members = exclude_bot_identity(members, connect)
            {:ok, resolve_members_with_context(action_items, members)}
          end
        end,
        deadline_ms
      )

    case result do
      {:ok, %{mapping: resolved} = context} ->
        Logger.info(
          "meeting_lark_owner_resolution outcome=complete resolved_count=#{map_size(resolved)}"
        )

        {:ok, context}

      {:error, {:provider_error, reason}} ->
        Logger.warning(
          "meeting_lark_owner_resolution outcome=retryable error_class=#{error_class(reason)}"
        )

        {:error, {:provider_owner_lookup, reason}}

      {:error, reason} ->
        Logger.info(
          "meeting_lark_owner_resolution outcome=unresolved reason=#{terminal_reason(reason)} resolved_count=0"
        )

        {:ok, LarkSuiteMeetingMembers.empty_context()}
    end
  end

  def resolve_with_roster(_state, _action_items, _opts),
    do: {:ok, LarkSuiteMeetingMembers.empty_context()}

  defp run_with_deadline(fun, timeout)
       when is_function(fun, 0) and is_integer(timeout) and timeout > 0 do
    task =
      SystemsRuntime.Task.async(fn ->
        try do
          {:result, fun.()}
        rescue
          exception -> {:lookup_crash, {:exception, exception.__struct__}}
        catch
          kind, reason -> {:lookup_crash, {kind, error_class(reason)}}
        end
      end)

    case SystemsClock.yield(task, timeout) || SystemsRuntime.Task.shutdown(task, :brutal_kill) do
      {:ok, {:result, result}} -> result
      {:ok, {:lookup_crash, reason}} -> {:error, {:provider_error, {:lookup_crash, reason}}}
      {:exit, reason} -> {:error, {:provider_error, {:lookup_exit, error_class(reason)}}}
      nil -> {:error, :lookup_deadline_exceeded}
    end
  end

  defp run_with_deadline(_fun, _timeout), do: {:error, :invalid_lookup_deadline}

  @doc false
  def collect_pages(fetch_page, max_pages \\ @max_pages)
      when is_function(fetch_page, 1) and is_integer(max_pages) and max_pages > 0,
      do: LarkSuiteMeetingMembers.collect_pages(fetch_page, max_pages)

  @doc false
  def resolve_members(action_items, members)
      when is_list(action_items) and is_list(members) do
    action_items
    |> resolve_members_with_context(members)
    |> Map.fetch!(:mapping)
  end

  def resolve_members(_action_items, _members), do: %{}

  @doc false
  def resolve_members_with_context(action_items, members),
    do: LarkSuiteMeetingMembers.resolve_members_with_context(action_items, members, "lark")

  @doc false
  defdelegate eligible_roster(members), to: LarkSuiteMeetingMembers

  defp members(state, connect, opts) do
    case trim(get_in(state, ["lark_ref", "chat_type"])) do
      "group" -> group_members(state, connect, opts)
      "p2p" -> p2p_member(state, connect, opts)
      _ -> {:error, :invalid_chat_type}
    end
  end

  defp group_members(state, connect, opts) do
    chat_id = trim(get_in(state, ["lark_ref", "chat_id"]))

    if chat_id == "" do
      {:error, :missing_chat_id}
    else
      fetch_page =
        Keyword.get_lazy(opts, :fetch_page, fn ->
          fn page_token ->
            params =
              %{"chat_id" => chat_id, "page_size" => @page_size}
              |> maybe_put("page_token", page_token)

            SalixIM.Provider.Lark.call(nil, connect, "lark.list_chat_members", params)
          end
        end)

      collect_pages(fetch_page)
    end
  end

  defp p2p_member(state, connect, opts) do
    sender_open_id = trim(get_in(state, ["source", "sender_open_id"]))

    if valid_open_id?(sender_open_id) do
      fetch_user =
        Keyword.get_lazy(opts, :fetch_user, fn ->
          fn user_id ->
            SalixIM.Provider.Lark.call(
              nil,
              connect,
              "lark.get_user",
              %{"user_id" => user_id, "user_id_type" => "open_id"}
            )
          end
        end)

      case fetch_user.(sender_open_id) do
        {:ok, %{"user" => user}} ->
          if verified_p2p_user?(user, sender_open_id),
            do: {:ok, [user]},
            else: {:error, :sender_identity_mismatch}

        {:ok, _unexpected} ->
          {:error, :invalid_user_response}

        {:error, reason} ->
          {:error, {:provider_error, reason}}

        other ->
          {:error, {:invalid_user_response, error_class(other)}}
      end
    else
      {:error, :missing_or_invalid_sender_open_id}
    end
  end

  defp connect(state, opts) do
    case Keyword.get(opts, :connect) do
      %{} = connect ->
        {:ok, connect}

      nil ->
        case SalixIM.ProviderConnects.get_active_connect_by_id(
               trim(state["group_id"]),
               trim(state["connect_id"]),
               "lark"
             ) do
          {:ok, connect} -> {:ok, connect}
          {:error, reason} -> {:error, {:provider_error, reason}}
        end

      _ ->
        {:error, :invalid_connect}
    end
  end

  defp exclude_bot_identity(members, connect) do
    bot_open_id = trim(connect["bot_open_id"])
    Enum.reject(members, &(trusted_user_id(&1) == bot_open_id))
  end

  defp validate_bot_identity(state, connect) do
    case trim(get_in(state, ["lark_ref", "chat_type"])) do
      "group" ->
        if valid_open_id?(connect["bot_open_id"]),
          do: :ok,
          else: {:error, :missing_or_invalid_bot_open_id}

      _ ->
        :ok
    end
  end

  defp verified_p2p_user?(%{} = user, sender_open_id) do
    open_id = trim(user["open_id"])

    open_id == sender_open_id and valid_open_id?(open_id)
  end

  defp verified_p2p_user?(_user, _sender_open_id), do: false

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp terminal_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp terminal_reason(_reason), do: "invalid_provider_response"
end
