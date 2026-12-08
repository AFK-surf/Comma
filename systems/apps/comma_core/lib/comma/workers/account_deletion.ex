defmodule Comma.Workers.AccountDeletion do
  @moduledoc """
  Stops the outside effects of a deleted account's Workspaces
  (`Comma.AccountDeletion`): each Group's IM connections are removed and its
  Cloud VM retired, so no channel or schedule reaches the Workspace's agents
  any more and none of them starts its Cloud VM.

  The operation row owns claim, retry and terminal failure. Each step repeats
  harmlessly, so a retry starts again from the first Workspace.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 12,
    unique: [period: :infinity, fields: [:worker, :queue, :args]]

  import Ecto.Query

  require Logger

  alias Comma.Accounts.UserAvatar
  alias Comma.Data.{ExternalOperation, Workspace}
  alias Comma.{Operations, Repo}

  @generation 1

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"operation_id" => operation_id},
        attempt: attempt,
        max_attempts: max_attempts
      }) do
    case run(operation_id, final_attempt?: attempt >= max_attempts) do
      {:ok, _operation} -> :ok
      {:busy, seconds} -> {:snooze, seconds}
      {:error, reason} -> {:error, "account_deletion:" <> classify(reason)}
    end
  end

  @doc false
  def run(operation_id, opts \\ []) when is_binary(operation_id) do
    case Operations.claim(operation_id, @generation) do
      {:ok, {:execute, operation}} -> retire(operation, Keyword.get(opts, :final_attempt?, false))
      {:ok, {_complete, operation}} -> {:ok, operation}
      {:error, :not_due} -> {:busy, 1}
      {:error, reason} -> {:error, reason}
    end
  end

  defp retire(%ExternalOperation{} = operation, final_attempt?) do
    ids = List.wrap(operation.metadata["workspace_ids"])
    collab_groups = List.wrap(operation.metadata["collaboration_groups"])
    linear_connection_ids = List.wrap(operation.metadata["linear_connection_ids"])

    result =
      try do
        workspaces =
          from(w in Workspace,
            where: w.id in ^ids and w.status == "deleted" and w.kind == "standard",
            order_by: w.id
          )
          |> Repo.all()

        billing_account_ids =
          workspaces
          |> Enum.map(& &1.billing_owner_id)
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()

        with :ok <-
               Enum.reduce_while(workspaces, :ok, fn workspace, :ok ->
                 case Comma.Salix.Client.retire_workspace_scope(payload(workspace)) do
                   :ok -> {:cont, :ok}
                   {:error, :salix_client_not_configured} -> {:cont, :ok}
                   {:error, reason} -> {:halt, {:error, reason}}
                 end
               end),
             :ok <-
               Enum.reduce_while(collab_groups, :ok, fn group, :ok ->
                 case Comma.Salix.Client.retire_collaboration_group(group) do
                   :ok -> {:cont, :ok}
                   {:error, :salix_client_not_configured} -> {:cont, :ok}
                   {:error, reason} -> {:halt, {:error, reason}}
                 end
               end),
             :ok <- retire_linear_connections(linear_connection_ids),
             :ok <- scrub_billing_customer_pii(billing_account_ids),
             :ok <- enqueue_pending_avatar_cleanups(operation.owner_id),
             :ok <- enqueue_salix_tenant_erasures(workspaces, collab_groups) do
          cleanup_analytics_person(operation.owner_id, final_attempt?)
        end
      rescue
        exception ->
          Logger.warning("Account deletion cleanup failed",
            exception: inspect(exception.__struct__)
          )

          {:error, {:provider_exception, exception.__struct__}}
      end

    case result do
      {:ok, posthog_person_deleted} ->
        case Operations.succeed(operation.operation_id, @generation, operation.owner_id, %{
               "workspaces" => length(ids),
               "posthog_person_deleted" => posthog_person_deleted
             }) do
          {:ok, {_kind, succeeded}} -> {:ok, succeeded}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        fail(operation, reason, final_attempt?)
    end
  end

  defp payload(workspace) do
    %{
      "id" => workspace.id,
      "salix_tenant_id" => workspace.salix_tenant_id,
      "default_group_id" => workspace.salix_group_id
    }
  end

  defp retire_linear_connections([]), do: :ok

  defp retire_linear_connections(connection_ids) do
    case Comma.Salix.Client.retire_linear_connections(connection_ids) do
      :ok -> :ok
      {:error, :salix_client_not_configured} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp scrub_billing_customer_pii([]), do: :ok

  defp scrub_billing_customer_pii(billing_account_ids) do
    case BillingCore.Accounts.scrub_provider_customer_pii(billing_account_ids) do
      {:ok, _count} -> :ok
      {:error, :billing_repo_not_started} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp enqueue_pending_avatar_cleanups(user_id) when is_binary(user_id) do
    from(a in UserAvatar,
      where: a.user_id == ^user_id and a.status == "cleanup",
      select: a.id
    )
    |> Repo.all()
    |> Enum.each(fn avatar_id ->
      _ =
        Oban.insert(
          Comma.Oban,
          Comma.Workers.ProfileAvatarCleanup.new(%{"avatar_id" => avatar_id})
        )
    end)

    :ok
  end

  defp enqueue_pending_avatar_cleanups(_user_id), do: :ok

  defp cleanup_analytics_person(user_id, final_attempt?) do
    if Comma.Analytics.person_deletion_configured?() do
      case Comma.Analytics.delete_person(user_id) do
        :ok ->
          {:ok, true}

        {:error, reason} ->
          if final_attempt? do
            # Best-effort anonymized `$identify` fallback before terminal failure
            # so real email PII does not remain in PostHog if Delete Person stays
            # unavailable.
            _ = Comma.Analytics.anonymize_deleted(user_id)
          end

          {:error, reason}
      end
    else
      Comma.Analytics.identify(user_id)
      {:ok, false}
    end
  end

  defp enqueue_salix_tenant_erasures(workspaces, collab_groups) do
    collab_by_tenant =
      collab_groups
      |> Enum.group_by(& &1["salix_tenant_id"], & &1["group_id"])

    Enum.each(workspaces, fn workspace ->
      extra = Map.get(collab_by_tenant, workspace.salix_tenant_id, [])

      _ =
        Comma.Workers.SalixTenantErasure.enqueue_for_workspace(workspace,
          extra_group_ids: extra
        )
    end)

    :ok
  end

  defp fail(operation, reason, final_attempt?) do
    error_class = classify(reason)

    if final_attempt? do
      case Operations.terminal_failed(operation.operation_id, @generation, error_class) do
        {:ok, _transition} -> {:error, reason}
        {:error, transition_reason} -> {:error, transition_reason}
      end
    else
      delay = min(300, trunc(:math.pow(2, min(operation.attempt, 8))))
      next_attempt_at = DateTime.add(SystemsClock.utc_now(), delay, :second)

      case Operations.retryable(operation.operation_id, @generation, error_class, next_attempt_at) do
        {:ok, _transition} -> {:error, reason}
        {:error, transition_reason} -> {:error, transition_reason}
      end
    end
  end

  defp classify({:provider_exception, _module}), do: "provider_exception"
  defp classify({kind, _detail}) when is_atom(kind), do: Atom.to_string(kind)
  defp classify(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp classify(_reason), do: "unknown"
end
