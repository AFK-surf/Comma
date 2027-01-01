defmodule Salix.Bindings.AgentDrive do
  @moduledoc """
  `SalixAgent.Drive` over the Synchronicity control-plane file API: a group
  resolves to its Drive binding (`Salix.Control.DriveBindings.handle/1`), and
  every operation is one `Salix.Drive.Files` call with it.

  Product-neutral: the binding is a Salix control record, written by Comma's
  Workspace convergence for a Comma deployment and by an operator in the Salix
  dashboard for a BridgeForTeams one.
  """

  @behaviour SalixAgent.Drive

  alias Salix.Control.DriveBindings
  alias Salix.Drive.Files

  @cross_group_walk_keys [
    :drive_handle,
    :views,
    :hosted_reader,
    :device_origin,
    :walk_state,
    :deadline_ms,
    :walk_init_error
  ]

  @impl true
  def list(group_id, path), do: list(group_id, path, [])

  @impl true
  def list(group_id, path, opts) when is_list(opts) do
    with {:ok, handle, effective_opts} <- resolve_walk_handle(group_id, opts) do
      pre_cached_auth_error? = Keyword.get(effective_opts, :views) == {:error, :auth}
      raw = Files.list(handle, path, effective_opts)

      result =
        if pre_cached_auth_error?,
          do: raw,
          else: tap_auth_failure(group_id, handle.token, raw)

      with {:ok, entries} <- result do
        {:ok, Enum.map(entries, &entry/1)}
      end
    end
  end

  @impl true
  def list_opts(group_id) do
    case resolve_handle(group_id) do
      {:ok, handle} ->
        opts = Files.new_walk_opts(handle)

        if Keyword.get(opts, :views) == {:error, :auth} do
          _ = heal_auth_failure(group_id, handle.token)
        end

        opts

      {:error, reason} ->
        [walk_init_error: {group_id, reason}]
    end
  end

  @impl true
  def walk_truncated?(opts) when is_list(opts), do: Files.walk_truncated?(opts)

  @impl true
  def stat(group_id, path), do: stat(group_id, path, [])

  @impl true
  def stat(group_id, path, opts) when is_list(opts) do
    with {:ok, handle, effective_opts} <- resolve_walk_handle(group_id, opts) do
      pre_cached_auth_error? = Keyword.get(effective_opts, :views) == {:error, :auth}

      stat_opts =
        if Keyword.has_key?(effective_opts, :views) or
             Keyword.has_key?(effective_opts, :hosted_reader) do
          effective_opts
        else
          Keyword.merge(Files.new_walk_opts(handle, effective_opts), effective_opts)
        end

      final_result =
        case Files.effective_stat(handle, path, stat_opts) do
          {:ok, empty} when empty in [:deleted, :none] ->
            if Keyword.get(stat_opts, :skip_dir_probe, false) do
              {:error, :not_found}
            else
              stat_dir(handle, path, stat_opts)
            end

          {:ok, top} ->
            {:ok,
             %{
               path: path,
               name: Path.basename(path),
               kind: top.kind,
               size: top.size,
               modified_at: modified_at(top.mtime_ns),
               root: top.root
             }}

          {:error, _} = error ->
            error
        end

      if pre_cached_auth_error?,
        do: final_result,
        else: tap_auth_failure(group_id, handle.token, final_result)
    end
  end

  @impl true
  def read(group_id, path, max_bytes) do
    with {:ok, handle} <- resolve_handle(group_id) do
      tap_auth_failure(group_id, handle.token, Files.read(handle, path, max_bytes))
    end
  end

  @impl true
  def read_for_edit(group_id, path, max_bytes) do
    with {:ok, handle} <- resolve_handle(group_id) do
      tap_auth_failure(group_id, handle.token, Files.read_with_etag(handle, path, max_bytes))
    end
  end

  @impl true
  def check_movable(group_id, path) do
    with {:ok, handle} <- resolve_handle(group_id) do
      tap_auth_failure(group_id, handle.token, Files.check_movable(handle, path))
    end
  end

  @impl true
  def stream(group_id, path) do
    with {:ok, handle} <- resolve_handle(group_id) do
      tap_auth_failure(group_id, handle.token, Files.stream(handle, path))
    end
  end

  @impl true
  def write(group_id, path, body, size, opts \\ []) do
    with {:ok, handle} <- resolve_handle(group_id),
         {:ok, result} <-
           tap_auth_failure(group_id, handle.token, Files.write(handle, path, body, size, opts)) do
      {:ok, %{size: result.size, root: result.root}}
    end
  end

  @impl true
  def delete(group_id, path) do
    with {:ok, handle} <- resolve_handle(group_id) do
      tap_auth_failure(group_id, handle.token, Files.delete(handle, path))
    end
  end

  @impl true
  def status(group_id) do
    case fetch_validated_handle(group_id) do
      {:ok, handle} ->
        case tap_auth_failure(group_id, handle.token, Files.status(handle)) do
          {:ok, %{browse_enabled: browse, attached: attached, writes: writes}} ->
            available = browse and attached

            {:ok,
             %{
               available: available,
               writable: available and writes,
               detail: status_detail(browse, attached, writes)
             }}

          {:error, reason} ->
            {:ok, %{available: false, writable: false, detail: describe(reason)}}
        end

      {:error, :not_configured} ->
        detail =
          if healable_binding?(group_id) do
            case heal_missing_binding(group_id) do
              {:ok, %{state: state}}
              when state in ["available", "scheduled", "executing", "retryable"] ->
                describe(:not_provisioned)

              {:ok, %{state: state}} when state in ["cancelled", "discarded"] ->
                "this group's automatic Drive setup failed recently and is cooling down before retrying; try again in a few minutes"

              _ ->
                describe(:not_configured)
            end
          else
            describe(:not_configured)
          end

        {:ok, %{available: false, writable: false, detail: detail}}

      {:error, reason} ->
        {:ok, %{available: false, writable: false, detail: describe(reason)}}
    end
  end

  defp resolve_walk_handle(group_id, opts) do
    case Keyword.get(opts, :drive_handle) do
      %Salix.Drive.Handle{group_id: ^group_id} = handle ->
        {:ok, handle, opts}

      %Salix.Drive.Handle{} ->
        with {:ok, handle} <- resolve_handle(group_id) do
          {:ok, handle, Keyword.drop(opts, @cross_group_walk_keys)}
        end

      _ ->
        case Keyword.get(opts, :walk_init_error) do
          {^group_id, reason} ->
            {:error, reason}

          {_other_group_id, _reason} ->
            with {:ok, handle} <- resolve_handle(group_id) do
              {:ok, handle, Keyword.drop(opts, @cross_group_walk_keys)}
            end

          _ ->
            with {:ok, handle} <- resolve_handle(group_id) do
              {:ok, handle, Keyword.delete(opts, :drive_handle)}
            end
        end
    end
  end

  defp tap_auth_failure(group_id, failed_token, {:error, :auth} = error) do
    _ = heal_auth_failure(group_id, failed_token)
    error
  end

  defp tap_auth_failure(_group_id, _failed_token, other), do: other

  defp heal_auth_failure(group_id, failed_token) do
    healer = SystemsRuntime.get_env(:salix_web, :drive_binding_healer)

    if is_atom(healer) and not is_nil(healer) and Code.ensure_loaded?(healer) and
         function_exported?(healer, :handle_drive_auth_failure_for_group, 2) do
      try do
        healer.handle_drive_auth_failure_for_group(group_id, failed_token)
      catch
        _, _ -> {:ok, :skipped}
      end
    else
      {:ok, :skipped}
    end
  end

  defp resolve_handle(group_id) do
    case DriveBindings.handle(group_id) do
      {:ok, handle} ->
        validate_handle_org(handle)

      {:error, :not_configured} ->
        if healable_binding?(group_id), do: _ = heal_missing_binding(group_id)
        {:error, :not_configured}

      {:error, _} = error ->
        error
    end
  end

  defp fetch_validated_handle(group_id) do
    with {:ok, handle} <- DriveBindings.handle(group_id) do
      validate_handle_org(handle)
    end
  end

  defp validate_handle_org(
         %Salix.Drive.Handle{source: "comma", sync_org_id: sync_org_id} = handle
       )
       when is_binary(sync_org_id) and sync_org_id != "" do
    healer = SystemsRuntime.get_env(:salix_web, :drive_binding_healer)

    if is_atom(healer) and not is_nil(healer) and Code.ensure_loaded?(healer) and
         function_exported?(healer, :validate_group_binding_org, 2) do
      try do
        case healer.validate_group_binding_org(handle.group_id, sync_org_id) do
          :ok -> {:ok, handle}
          {:error, :not_configured} -> {:error, :not_configured}
          {:error, _} -> {:error, :unavailable}
          _ -> {:error, :unavailable}
        end
      catch
        _, _ -> {:error, :unavailable}
      end
    else
      {:ok, handle}
    end
  end

  defp validate_handle_org(handle), do: {:ok, handle}

  defp healable_binding?(group_id) do
    case DriveBindings.stored(group_id) do
      {:error, :not_found} -> true
      {:ok, %{"source" => "comma", "enabled" => enabled}} when enabled != false -> true
      _ -> false
    end
  end

  defp heal_missing_binding(group_id) do
    healer = SystemsRuntime.get_env(:salix_web, :drive_binding_healer)

    if is_atom(healer) and not is_nil(healer) and Code.ensure_loaded?(healer) and
         function_exported?(healer, :ensure_enqueued_for_group, 1) do
      try do
        healer.ensure_enqueued_for_group(group_id)
      catch
        _, _ -> {:ok, :skipped}
      end
    else
      {:ok, :skipped}
    end
  end

  defp status_detail(false, _attached, _writes),
    do: "browsing is turned off for this group's Drive in Synchronicity"

  defp status_detail(true, false, _writes),
    do:
      "no Drive replica is attached yet; sign in to Comma on a desktop device so it can publish and sync the Drive"

  defp status_detail(true, true, false),
    do: "the Drive can be read; its hosted replica is not taking writes right now"

  defp status_detail(true, true, true),
    do:
      "the Drive can be read and written; a write becomes the hosted copy's version and reaches the user's devices at their next sync"

  defp describe(:not_configured), do: "this group has no Drive binding; an operator can add one"
  defp describe(reason), do: SalixAgent.DriveMount.describe(reason)

  defp entry(%{} = raw) do
    %{
      path: raw.path,
      name: raw.name,
      kind: raw.kind,
      size: raw.size,
      modified_at: modified_at(raw.mtime_ns)
    }
  end

  defp modified_at(mtime_ns) when is_integer(mtime_ns) and mtime_ns > 0,
    do: div(mtime_ns, 1_000_000_000)

  defp modified_at(_mtime_ns), do: nil

  defp stat_dir(handle, path, opts) do
    case Files.dir_exists?(handle, path, opts) do
      {:ok, true} ->
        {:ok,
         %{
           path: path,
           name: Path.basename(path),
           kind: "dir",
           size: 0,
           modified_at: nil
         }}

      {:ok, false} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, _} = error ->
        error
    end
  end
end
