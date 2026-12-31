defmodule SalixMeetNative do
  @moduledoc false

  alias SalixMeetNative.{CodeClaim, Runtime, TokenFactory}

  @supervisor SalixMeetNative.SessionSupervisor

  @spec join(map(), keyword()) :: {:ok, pid(), :started | :reused} | {:error, term()}
  def join(%{"meeting_id" => meeting_id} = request, opts) when is_binary(meeting_id) do
    case String.trim(meeting_id) do
      "" ->
        {:error, :missing_meeting_id}

      meeting_id ->
        request = Map.put(request, "meeting_id", meeting_id)

        case :global.whereis_name(key(meeting_id)) do
          pid when is_pid(pid) ->
            case Runtime.phase(pid) do
              :active -> {:ok, pid, :reused}
              phase when phase in [:draining, :busy] -> {:error, :runtime_draining}
              :dead -> start_new(request, meeting_id, opts)
            end

          :undefined ->
            start_new(request, meeting_id, opts)
        end
    end
  end

  def join(_request, _opts), do: {:error, :missing_meeting_id}

  @spec leave(String.t()) :: :ok | {:error, :not_found}
  def leave(meeting_id) do
    case :global.whereis_name(key(meeting_id)) do
      :undefined -> {:error, :not_found}
      pid -> Runtime.leave(pid)
    end
  end

  @spec send_chat(String.t(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def send_chat(meeting_id, text, message_id \\ nil),
    do: call(meeting_id, &Runtime.send_chat(&1, text, message_id))

  @spec session_status(String.t()) :: {:ok, :live | :none}
  def session_status(meeting_id) do
    case :global.whereis_name(key(meeting_id)) do
      pid when is_pid(pid) -> {:ok, :live}
      :undefined -> {:ok, :none}
    end
  end

  @spec join_status(String.t()) :: {:ok, :active | :draining | :none}
  def join_status(meeting_id) do
    case :global.whereis_name(key(meeting_id)) do
      pid when is_pid(pid) ->
        case Runtime.phase(pid) do
          :active -> {:ok, :active}
          phase when phase in [:draining, :busy] -> {:ok, :draining}
          :dead -> {:ok, :none}
        end

      :undefined ->
        {:ok, :none}
    end
  end

  @spec local_status(String.t()) :: :live | :none
  def local_status(meeting_id) do
    case :global.whereis_name(key(meeting_id)) do
      pid when is_pid(pid) and node(pid) == node() -> :live
      _ -> :none
    end
  end

  @spec list() :: [String.t()]
  def list do
    for {__MODULE__, meeting_id} <- :global.registered_names(),
        is_binary(meeting_id),
        do: meeting_id
  end

  defp start_new(request, meeting_id, opts) do
    code = meeting_code(request["meet_url"])
    keys = claim_keys(request, code, opts)

    case existing_claim_owner(keys) do
      owner when is_pid(owner) ->
        reused(owner, meeting_id)

      nil ->
        start_checked(request, meeting_id, keys, opts)
    end
  end

  defp start_checked(request, meeting_id, claim_keys, opts) do
    names = [name: name(meeting_id), code_names: Enum.map(claim_keys, &{:global, &1})]
    spec = {Runtime, opts |> Keyword.merge(names) |> Keyword.put(:request, request)}

    case DynamicSupervisor.start_child(@supervisor, spec) do
      {:ok, pid} -> {:ok, pid, :started}
      {:error, {:already_started, pid}} when is_pid(pid) -> reused(pid, meeting_id)
      {:error, _} = error -> error
    end
  end

  # One bot per group+Meet code (and per authenticated Google profile+Meet code).
  # Guest bots of different groups may join the same Google Meet concurrently.
  defp reused(pid, meeting_id) do
    if :global.whereis_name(key(meeting_id)) == pid do
      case Runtime.phase(pid) do
        :active -> {:ok, pid, :reused}
        _ -> {:error, :runtime_draining}
      end
    else
      {:error, :meet_in_use}
    end
  end

  defp existing_claim_owner(keys) do
    Enum.find_value(keys, fn claim_key ->
      case :global.whereis_name(claim_key) do
        claim when is_pid(claim) ->
          case CodeClaim.owner(claim) do
            owner when is_pid(owner) -> owner
            :undefined -> nil
          end

        _ ->
          nil
      end
    end)
  end

  defp claim_keys(_request, nil, _opts), do: []

  defp claim_keys(request, code, opts) do
    business_key =
      case trim_opt(request["group_id"]) do
        nil -> code_key(code)
        group_id -> group_code_key(group_id, code)
      end

    case authenticated_profile(opts) do
      nil -> [business_key]
      profile -> [business_key, account_code_key(profile, code)]
    end
  end

  defp authenticated_profile(opts) do
    session_module = Keyword.get(opts, :session_module, SalixMeetNative.Session)

    if session_module == SalixMeetNative.GuestSession do
      nil
    else
      opts
      |> Keyword.get(:session, [])
      |> Keyword.get(:profile)
      |> trim_opt()
    end
  end

  defp trim_opt(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_opt(_value), do: nil

  defp call(meeting_id, fun) do
    case :global.whereis_name(key(meeting_id)) do
      :undefined -> {:error, :not_found}
      pid -> fun.(pid)
    end
  catch
    :exit, _ -> {:error, :not_found}
  end

  defp meeting_code(url) when is_binary(url) do
    case TokenFactory.normalize_meeting_url(url) do
      {:ok, normalized} -> normalized |> URI.parse() |> Map.get(:path) |> String.trim("/")
      _ -> nil
    end
  end

  defp meeting_code(_url), do: nil

  defp name(meeting_id), do: {:global, key(meeting_id)}
  defp key(meeting_id), do: {__MODULE__, meeting_id}
  defp code_key(code), do: {__MODULE__, :code, code}
  defp group_code_key(group_id, code), do: {__MODULE__, :group_code, group_id, code}
  defp account_code_key(profile, code), do: {__MODULE__, :account_code, profile, code}
end
