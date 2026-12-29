defmodule BridgeForTeams.OwnerNotifications.Worker do
  @moduledoc """
  Sends recorded owner notifications. Each tick leases at most `batch` due
  rows (moving their `send_after` forward), so a Pod that dies mid-send hands
  them to the next tick, and sends each one to the swarm's current owners.

  A send that fails is retried after the lease, up to `@max_attempts` times.
  Notifications not sent within a day expire: by then the next day's alert
  has its own row.

  A summary of external message bursts due late in one UTC day may come up for
  sending in the next, which has its own: a day that had one sends no second.
  Its counts go on into the next day's.
  """
  use SystemsRuntime.Server

  import Ecto.Query

  require Logger

  alias BridgeForTeams.{OwnerNotifications, Repo, TeamsMail}
  alias BridgeForTeams.Schema.{Organization, OwnerNotification, Project}

  @default_interval_ms 60_000
  @default_batch 10
  @lease_seconds 300
  @max_attempts 5
  @expire_seconds 86_400

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Send what is due now; returns how many rows it handled. `:now` is a time, or
  a function that tells it: a send may end on another UTC day than it began.
  """
  @spec run_once(keyword()) :: {:ok, non_neg_integer()}
  def run_once(opts \\ []) do
    clock = clock(opts[:now])
    now = clock.()
    expire(now)

    if TeamsMail.configured?() do
      due = lease(now, Keyword.get(opts, :batch, @default_batch))
      Enum.each(due, &deliver(&1, clock))
      {:ok, length(due)}
    else
      {:ok, 0}
    end
  end

  defp clock(nil), do: fn -> SystemsClock.timestamp(:utc_datetime_usec) end
  defp clock(%DateTime{} = now), do: fn -> now end
  defp clock(clock) when is_function(clock, 0), do: clock

  defp expire(now) do
    cutoff = DateTime.add(now, -@expire_seconds, :second)

    from(n in OwnerNotification, where: n.status == "pending" and n.created_at < ^cutoff)
    |> Repo.update_all(set: [status: "expired", updated_at: now])
  end

  # One row of a subject at a time, its oldest, and none while another is being
  # sent: whether a day had its email is known only once that send ended. The
  # lock makes nodes lease in turn; it is not held while anything is sent.
  defp lease(now, batch) do
    sending =
      from(o in OwnerNotification,
        where:
          o.project_id == parent_as(:due).project_id and o.kind == parent_as(:due).kind and
            o.ref == parent_as(:due).ref and o.status == "pending" and o.attempts > 0 and
            o.send_after > ^now
      )

    oldest =
      from(n in OwnerNotification,
        as: :due,
        where: n.status == "pending" and n.send_after <= ^now and not exists(sending),
        distinct: [n.project_id, n.kind, n.ref],
        order_by: [n.project_id, n.kind, n.ref, asc: n.send_after, asc: n.id],
        select: %{id: n.id, send_after: n.send_after}
      )

    ids =
      from(n in subquery(oldest), order_by: [asc: n.send_after], limit: ^batch, select: n.id)

    {:ok, leased} =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtext('owner_notifications:lease'))")

        {_count, rows} =
          from(n in OwnerNotification, where: n.id in subquery(ids), select: n)
          |> Repo.update_all(
            set: [send_after: DateTime.add(now, @lease_seconds, :second), updated_at: now],
            inc: [attempts: 1]
          )

        rows
      end)

    leased
  end

  defp deliver(%OwnerNotification{} = n, clock) do
    now = clock.()
    if sent_today?(n, now), do: carry_over(n, now), else: send_now(n, clock)
  end

  defp sent_today?(%OwnerNotification{kind: "external_message_burst"} = n, now) do
    today = DateTime.new!(DateTime.to_date(now), ~T[00:00:00.000000], "Etc/UTC")

    Repo.exists?(
      from(o in OwnerNotification,
        where:
          o.project_id == ^n.project_id and o.kind == ^n.kind and o.ref == ^n.ref and
            o.status == "sent" and o.sent_at >= ^today
      )
    )
  end

  defp sent_today?(_n, _now), do: false

  defp carry_over(n, now) do
    {:ok, _} =
      Repo.transaction(fn ->
        :ok = OwnerNotifications.carry_over(n, now)
        finish(n, "skipped", "carried_over", now)
      end)
  end

  defp send_now(%OwnerNotification{} = n, clock) do
    with %Project{} = project <- Repo.get(Project, n.project_id),
         %Organization{} = org <- Repo.get(Organization, project.org_id),
         [_ | _] = recipients <- OwnerNotifications.owner_emails(project, n.kind) do
      {subject, body} = OwnerNotifications.render(n, project, org, base_url())

      case TeamsMail.send_email(recipients, subject, body) do
        :ok -> finish(n, "sent", nil, clock.())
        {:error, reason} -> retry(n, reason, clock.())
      end
    else
      _no_project_or_owner -> finish(n, "skipped", "no_recipients", clock.())
    end
  rescue
    exception ->
      Logger.error("bridge_for_teams.owner_notifications.crashed #{Exception.message(exception)}")
      retry(n, :crashed, clock.())
  end

  defp retry(%OwnerNotification{attempts: attempts} = n, reason, now)
       when attempts >= @max_attempts,
       do: finish(n, "failed", reason_class(reason), now)

  defp retry(%OwnerNotification{} = n, reason, now) do
    from(o in OwnerNotification, where: o.id == ^n.id)
    |> Repo.update_all(set: [last_error: reason_class(reason), updated_at: now])
  end

  defp finish(%OwnerNotification{} = n, status, error, now) do
    from(o in OwnerNotification, where: o.id == ^n.id)
    |> Repo.update_all(
      set: [
        status: status,
        last_error: error,
        sent_at: if(status == "sent", do: now),
        updated_at: now
      ]
    )
  end

  # Errors carry no addresses or content (`SalixStore.Postmark`).
  defp reason_class({:postmark, status, code}), do: "postmark_#{status}_#{code || "unknown"}"
  defp reason_class({:transport, _reason}), do: "transport"
  defp reason_class(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_class(_reason), do: "unknown"

  defp base_url, do: SystemsRuntime.get_env(:bridge_for_teams_web, :public_base_url)

  @impl true
  def init(opts) do
    cfg = SystemsRuntime.get_env(:bridge_for_teams_core, __MODULE__, [])

    interval =
      Keyword.get(opts, :interval_ms, Keyword.get(cfg, :interval_ms, @default_interval_ms))

    schedule(interval)
    {:ok, %{interval_ms: interval}}
  end

  @impl true
  def handle_info(:deliver, state) do
    try do
      run_once()
    rescue
      exception ->
        Logger.error(
          "bridge_for_teams.owner_notifications.worker.failed #{Exception.message(exception)}"
        )
    end

    schedule(state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule(interval_ms),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :deliver, interval_ms)
end
