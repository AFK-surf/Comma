defmodule SalixAgent.Browser do
  @moduledoc "Browser resources owned by Runtime Sessions. Durable admission serializes all browser mutations across nodes."
  alias SalixStore.{BrowserSettings, BrowserBindings, BrowserStorage, Ids}
  alias SalixAgent.Browser.Driver

  @operations ~w(tabs new_tab close_tab navigate snapshot screenshot click fill press scroll select wait actions dialog request_control take_control return_control input release_keys close clear_storage checkpoint asc_provision asc_revoke_key)
  @capture_size {1200, 630}
  # Failures before any input reached the page release admission at once.
  @local_failures ~w(driver_busy invalid_input invalid_url stale_element tab_not_found unsupported_operation target_not_found ambiguous_target wait_timeout dialog_open navigation_failed not_on_app_store_connect)
  @read_operations ~w(tabs snapshot screenshot wait)
  def owner(ctx) do
    agent = ctx.agent_id

    %{
      agent_id: agent,
      session_id: ctx.session_id,
      group_id: Ids.group_id_from_agent!(agent),
      tenant_id: Ids.tenant_id_from_agent!(agent)
    }
  end

  @doc "Pixel size of a page capture: the Open Graph image size that every link preview accepts."
  def capture_size, do: @capture_size

  @doc "Whether the tenant's Browser Run settings can capture a page."
  def capture_available?(tenant_id), do: capture_access(tenant_id) == :ok

  @doc "Checks access to a capture, including one already stored."
  def capture_access(tenant_id) do
    with {:ok, _settings} <- capture_settings(tenant_id), do: :ok
  end

  @doc "A JPEG of a public page's first screen, outside any Runtime Session's browser."
  def capture_page(tenant_id, url) do
    with {:ok, settings} <- capture_settings(tenant_id),
         {:ok, token} <- BrowserSettings.unseal(settings.token_ciphertext, settings.scope) do
      provider().screenshot(settings, token, url, @capture_size)
    end
  end

  # A capture is a Quick Action, which Browser Run's guardrails do not cover:
  # settings that limit the destination domains never capture.
  defp capture_settings(tenant_id) do
    case BrowserSettings.resolve(tenant_id) do
      {:ok, %{allowed_domains: domains}} when is_list(domains) ->
        {:error, :browser_capture_restricted}

      other ->
        other
    end
  end

  def execute(owner, operation, args, principal \\ :agent) do
    started = SystemsClock.monotonic_time()
    result = do_execute(owner, operation, args, principal)

    try do
      Salix.Telemetry.emit_operation(
        "salix_agent",
        if(operation == "checkpoint", do: "browser_storage_checkpoint", else: "browser_command"),
        "salix",
        outcome(result),
        SystemsClock.monotonic_time() - started
      )
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    result
  end

  defp outcome({:ok, %{storage_error: error}}) when not is_nil(error), do: "error"
  defp outcome({:ok, _}), do: "ok"
  defp outcome(_), do: "error"

  defp do_execute(owner, operation, args, principal) do
    with true <- operation in ["open" | @operations],
         true <- operation != "checkpoint" or principal == :checkpoint,
         true <-
           operation not in ["asc_provision", "asc_revoke_key"] or principal == :asc_provision,
         true <- operation != "clear_storage" or is_binary(principal),
         {:ok, settings} <- allowed_settings(owner, operation) do
      if operation == "open",
        do: open(owner, settings),
        else: run(owner, operation, args, principal)
    else
      false -> {:error, :unsupported_browser_operation}
      error -> error
    end
  rescue
    _ -> {:error, :browser_unavailable}
  catch
    :exit, _ -> {:error, :browser_outcome_unknown}
  end

  defp allowed_settings(_owner, op) when op in ["close", "clear_storage"], do: {:ok, nil}
  defp allowed_settings(owner, _), do: BrowserSettings.resolve(owner.tenant_id)

  defp open(owner, settings) do
    with :ok <- recover_expired(owner) do
      open_current(owner, settings)
    end
  end

  defp recover_expired(owner) do
    case BrowserBindings.active(owner) do
      nil ->
        :ok

      %{provider_id: nil} = holder ->
        case BrowserBindings.expire(holder) do
          {:ok, _} -> :ok
          {:error, :browser_creation_pending} -> :ok
          error -> error
        end

      holder ->
        case expire_if_gone(holder) do
          {:ok, :active} -> :ok
          {:ok, :expired} -> :ok
          {:error, :browser_operation_superseded} -> :ok
          error -> error
        end
    end
  end

  @doc """
  Reconciles a ready binding whose driver is no longer alive against the
  provider. If the provider confirms `:expired`, closes the binding and
  completes any pending browser control handoff.
  """
  def reconcile_expired(%{status: "ready", provider_id: id} = row) when is_binary(id) do
    if match?({:ok, _}, Driver.observe(row)) do
      {:ok, :active}
    else
      expire_if_gone(row)
    end
  rescue
    _ -> {:error, :browser_unavailable}
  catch
    :exit, _ -> {:error, :browser_outcome_unknown}
  end

  def reconcile_expired(_), do: {:ok, :active}

  defp expire_if_gone(%{provider_id: id} = row) when is_binary(id) do
    with {:ok, token} <- BrowserSettings.unseal(row.token_ciphertext, row.credential_scope),
         {:ok, status} <- provider().status(row, token) do
      case status do
        :active ->
          {:ok, :active}

        :expired ->
          case BrowserBindings.expire(row) do
            {:ok, _} ->
              Driver.stop(row)
              SalixAgent.CapabilityRequests.complete_browser_control(row, "closed")
              {:ok, :expired}

            {:error, :browser_operation_superseded} ->
              case BrowserBindings.get(row) do
                nil ->
                  SalixAgent.CapabilityRequests.complete_browser_control(row, "closed")
                  {:ok, :expired}

                %{status: "closed"} ->
                  SalixAgent.CapabilityRequests.complete_browser_control(row, "closed")
                  {:ok, :expired}

                _ ->
                  {:error, :browser_operation_superseded}
              end

            error ->
              error
          end
      end
    end
  rescue
    _ -> {:error, :browser_unavailable}
  catch
    :exit, _ -> {:error, :browser_outcome_unknown}
  end

  defp expire_if_gone(_), do: {:ok, :active}

  defp open_current(owner, settings) do
    case BrowserBindings.get(owner) do
      %{status: "ready"} = row ->
        with :ok <- Driver.activate(row), do: {:ok, BrowserBindings.public(row)}

      nil ->
        create(owner, settings)

      %{status: "closed"} ->
        create(owner, settings)

      _ ->
        {:error, :browser_outcome_pending}
    end
  end

  defp create(owner, settings) do
    with {:ok, row} <- BrowserBindings.reserve(owner, settings),
         {:ok, token} <- BrowserSettings.unseal(row.token_ciphertext, row.credential_scope) do
      case provider().create(row, token) do
        {:ok, %{"sessionId" => id}} ->
          with {:ok, restoring} <- BrowserBindings.record_provider(row, id),
               {:ok, snapshot} <- BrowserStorage.load(restoring),
               {:ok, _} <- Driver.call(restoring, "storage_restore", snapshot),
               {:ok, tabs} <- Driver.call(restoring, "tabs"),
               {:ok, ready} <- BrowserBindings.finish(restoring, %{status: "ready"}) do
            {:ok, Map.merge(BrowserBindings.public(ready), tabs)}
          end

        _ ->
          {:error, :browser_create_outcome_unknown}
      end
    end
  end

  defp run(owner, "checkpoint", _, :checkpoint) do
    case BrowserBindings.get(owner) do
      %{status: "ready", pending: nil} = row ->
        result = save(row, false)
        error = storage_error(result)
        BrowserStorage.checkpoint_result(row, error)
        {:ok, %{storage_error: error}}

      _ ->
        {:error, :browser_driver_busy}
    end
  end

  defp run(owner, operation, args, principal) do
    claim_principal =
      if principal == :asc_provision, do: :agent, else: principal

    with {:ok, row} <- BrowserBindings.claim(owner, claim_principal, operation) do
      result =
        try do
          dispatch(row, operation, args, principal)
        catch
          :exit, _ -> {:error, :browser_outcome_unknown}
        end

      case result do
        {:ok, value, updates} ->
          with {:ok, final} <- BrowserBindings.finish(row, updates) do
            if operation in ["return_control", "close", "clear_storage"] do
              SalixAgent.CapabilityRequests.complete_browser_control(
                owner,
                if(operation == "return_control", do: "returned", else: "closed")
              )
            end

            {:ok, Map.merge(BrowserBindings.public(final), value)}
          end

        {:error, :browser_driver_unavailable} ->
          # Driver was never reached, so no remote mutation ran. Expire if the
          # provider session is gone; otherwise release admission so callers can retry.
          case expire_if_gone(row) do
            {:ok, :expired} ->
              {:error, :browser_not_ready}

            _ ->
              BrowserBindings.finish(row, %{})
              {:error, :browser_driver_unavailable}
          end

        {:error, :browser_outcome_unknown} when operation in @read_operations ->
          case expire_if_gone(row) do
            {:ok, :expired} ->
              {:error, :browser_not_ready}

            _ ->
              BrowserBindings.finish(row, %{})
              {:error, :browser_outcome_unknown}
          end

        {:error, :browser_outcome_unknown} ->
          {:error, :browser_outcome_unknown}

        {:error, reason, details} when reason in @local_failures ->
          BrowserBindings.finish(row, %{})
          {:error, reason, details}

        {:error, reason, _} ->
          if operation in @read_operations, do: BrowserBindings.finish(row, %{})
          {:error, reason}

        {:error, reason} ->
          # Provider errors can follow a remote effect. Only explicit local
          # validation errors (and read-only queries) release admission.
          if operation in @read_operations or reason in [:browser_driver_busy | @local_failures] do
            BrowserBindings.finish(row, %{})
          end

          {:error, reason}
      end
    end
  end

  defp dispatch(%{provider_id: nil}, op, _, _) when op in ["close", "clear_storage"] do
    {:ok, %{},
     %{
       status: "closed",
       token_ciphertext: "",
       control: "agent",
       controller: nil,
       clear_storage: op == "clear_storage"
     }}
  end

  defp dispatch(row, op, _, _) when op in ["close", "clear_storage"] do
    # An uncertain mutation may still run remotely. Do not bless its state as
    # a new checkpoint. Provider deletion must finish before another task opens.
    saved =
      if op == "clear_storage" or row.options["shared_storage"] != true,
        do: {:ok, :skipped},
        else:
          if(row.interrupted or row.status != "ready",
            do: {:error, :browser_storage_not_saved},
            else: save(row)
          )

    with {:ok, token} <- BrowserSettings.unseal(row.token_ciphertext, row.credential_scope),
         {:ok, _} <- provider().close(row, token) do
      Driver.stop(row)

      {:ok, %{},
       %{
         status: "closed",
         controller: nil,
         controller_expires_at: nil,
         control: "agent",
         token_ciphertext: "",
         clear_storage: op == "clear_storage",
         storage_error: storage_error(saved)
       }}
    end
  end

  defp dispatch(row, "request_control", _, :agent) do
    with :ok <- Driver.activate(row) do
      tab = active_tab_info(row)

      {:ok,
       Map.merge(
         %{
           "message" =>
             "Open Browser in Comma and take control. Browser actions remain paused until you return control."
         },
         tab
       ), %{control: "handoff_pending"}}
    end
  end

  defp dispatch(row, "take_control", _, principal) when is_binary(principal) do
    with :ok <- Driver.activate(row) do
      {:ok, %{},
       %{
         control: "human",
         controller: principal,
         controller_expires_at: DateTime.add(SystemsClock.utc_now(), 10, :second)
       }}
    end
  end

  defp dispatch(row, "return_control", args, principal) when is_binary(principal) do
    with :ok <- release_keys_for_return(row, args) do
      case Driver.call(row, "snapshot", args) do
        {:ok, snapshot} ->
          saved = save(row)

          {:ok, snapshot,
           %{
             control: "agent",
             controller: nil,
             controller_expires_at: nil,
             storage_error: storage_error(saved)
           }}

        {:error, "dialog_open", details} ->
          saved = save(row)
          details_map = if is_map(details), do: details, else: %{}

          {:ok, Map.merge(%{"dialog_open" => true}, details_map),
           %{
             control: "agent",
             controller: nil,
             controller_expires_at: nil,
             storage_error: storage_error(saved)
           }}

        {:error, "dialog_open"} ->
          saved = save(row)

          {:ok, %{"dialog_open" => true},
           %{
             control: "agent",
             controller: nil,
             controller_expires_at: nil,
             storage_error: storage_error(saved)
           }}

        error ->
          error
      end
    end
  end

  defp dispatch(row, operation, args, _) do
    case Driver.call(row, operation, args) do
      {:ok, value} -> {:ok, value, %{}}
      error -> error
    end
  end

  defp release_keys_for_return(row, args) do
    case Driver.call(row, "release_keys", args) do
      {:ok, _} -> :ok
      {:error, "dialog_open"} -> :ok
      {:error, "dialog_open", _} -> :ok
      error -> error
    end
  end

  defp active_tab_info(row) do
    case Driver.call(row, "tabs", %{}) do
      {:ok, %{"tabs" => tabs} = payload} when is_list(tabs) ->
        active_id = payload["active_tab_id"]

        chosen =
          Enum.find(tabs, fn tab -> is_map(tab) and tab["tab_id"] == active_id end) ||
            List.first(tabs)

        %{}
        |> then(fn map ->
          url = is_map(chosen) && chosen["url"]

          if is_binary(url) and url != "" and url != "about:blank",
            do: Map.put(map, "url", url),
            else: map
        end)
        |> then(fn map ->
          title = is_map(chosen) && chosen["title"]
          if is_binary(title) and title != "", do: Map.put(map, "title", title), else: map
        end)

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  def checkpoint(owner), do: execute(owner, "checkpoint", %{}, :checkpoint)

  defp save(row, all \\ true) do
    save_batches(row, all, nil, SystemsClock.monotonic_time(:millisecond) + 15_000)
  end

  defp save_batches(row, all, remaining, deadline) do
    saved_at = BrowserStorage.saved_at(row)

    with true <- row.options["shared_storage"] == true,
         true <- SystemsClock.monotonic_time(:millisecond) < deadline,
         {:ok, snapshot} <-
           Driver.call(row, "storage_export", %{
             "timeout_ms" => max(1, deadline - SystemsClock.monotonic_time(:millisecond))
           }),
         {:ok, :saved} <- BrowserStorage.save(row, snapshot, saved_at) do
      remaining = if is_nil(remaining), do: snapshot["remaining"], else: max(0, remaining - 4)

      if all and remaining > 0,
        do: save_batches(row, all, remaining, deadline),
        else: {:ok, :saved}
    else
      false -> save_error(:browser_storage_limit, remaining)
      {:error, reason} -> save_error(reason, remaining)
    end
  rescue
    _ -> save_error(:browser_storage_unavailable, remaining)
  catch
    :exit, _ -> save_error(:browser_storage_unavailable, remaining)
  end

  defp save_error(reason, nil), do: {:error, reason}
  defp save_error(_, _), do: {:error, :browser_storage_partially_saved}

  defp storage_error({:error, :browser_storage_partially_saved}),
    do: "browser_storage_partially_saved"

  defp storage_error({:ok, _}), do: nil
  defp storage_error(_), do: "browser_storage_not_saved"

  def test_settings(scope) do
    with {:ok, settings} <- BrowserSettings.selected_scope(scope),
         {:ok, token} <- BrowserSettings.unseal(settings.token_ciphertext, scope) do
      row = %{account_id: settings.account_id, options: %{}}

      case provider().create(row, token) do
        {:ok, %{"sessionId" => id}} ->
          case provider().close(Map.put(row, :provider_id, id), token) do
            {:ok, _} -> {:ok, :connected}
            _ -> {:error, :browser_test_cleanup_failed}
          end

        _ ->
          {:error, :browser_connection_test_failed}
      end
    end
  rescue
    _ -> {:error, :browser_settings_unavailable}
  end

  def provider,
    do: SystemsRuntime.get_env(:salix_agent, :browser_provider, SalixAgent.Browser.Cloudflare)
end
