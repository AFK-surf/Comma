defmodule CommaWeb.ProactiveFileThread do
  @moduledoc "Read only the authorized root. Cache only the turns the ranker can see."
  use SystemsRuntime.Server
  alias CommaWeb.{ProactiveAnchorRead, ProactiveTr}
  alias CommaWeb.ProactiveTr.Drafts
  alias SystemsRuntime.{Server, TaskSupervisor}

  def start_link(_), do: Server.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_), do: {:ok, :ets.new(__MODULE__, [:private])}

  @impl true
  def handle_call({:get, key, binding}, _, table) do
    now = now()

    value =
      case :ets.lookup(table, key) do
        [{_, ^binding, expires, turns}] when expires > now -> turns
        _ -> nil
      end

    {:reply, value, table}
  end

  def handle_call({:put, key, binding, value}, _, table) do
    if :ets.info(table, :size) >= 256 do
      :ets.select_delete(table, [{{:_, :_, :"$1", :_}, [{:"=<", :"$1", now()}], [true]}])
      if :ets.info(table, :size) >= 256, do: :ets.delete(table, :ets.first(table))
    end

    :ets.insert(table, {key, binding, now() + Comma.ProactiveTrUsage.file_cooldown_ms(), value})
    {:reply, value, table}
  end

  def fetch(%{anchor: nil}, _, _, _, _), do: {:ok, nil}

  def fetch(request, user, session, workspace_id, deadline) do
    input = String.trim(request.input_text)

    load = fn stop -> read(user, session, workspace_id, request.anchor, deadline, stop) end

    case bounded(deadline, load) do
      {[_ | _] = turns, at} when input != "" or at == :undated ->
        {:ok, turns}

      {turns, at} when input == "" ->
        if is_integer(at) and (SystemsClock.system_time(:millisecond) - at) in -30_000..900_000,
          do: {:ok, turns},
          else: {:error, "no_peer_turn"}

      _ ->
        fallback(input, nil)
    end
  end

  def fallback(input, value) do
    if String.length(String.trim(input)) < 2,
      do: {:error, "no_thread_context"},
      else: {:ok, value}
  end

  defp bounded(deadline, fun) do
    current = now()
    remaining = deadline - current
    stop = min(current + div(remaining, 2), deadline - 180)

    if stop > current do
      task = TaskSupervisor.async_nolink(__MODULE__.Tasks, fn -> fun.(stop) end)

      case SystemsClock.yield(task, max(stop - now(), 0)) ||
             SystemsRuntime.Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> if now() <= stop, do: result
        _ -> nil
      end
    end
  catch
    :exit, _ -> nil
  end

  defp read(user, session, id, anchor, deadline, stop) do
    with {:ok, workspace} <- Comma.Workspaces.authorize(user, session, id),
         c = %{workspace: workspace, workspace_id: id, owner_id: user["id"]},
         ports = ProactiveTr.ports(c),
         {:ok, scope} <- Drafts.scope_for(c, ports, anchor["type"]),
         {:ok, root} <- Drafts.root_for(scope, anchor) do
      key = {scope.owner_id, id, root.root_key, root.subject}
      binding = binding(scope, root)

      Server.call(__MODULE__, {:get, key, binding}, :infinity) ||
        load(key, binding, scope, root, ports, deadline, stop)
    else
      _ -> nil
    end
  end

  defp binding(scope, root) do
    grant = scope.grants[root.anchor_type]

    {scope.profile.id, scope.reset_generation, grant.source["connectionId"],
     grant.identity["connection_id"], grant.identity["consent_revision"]}
  end

  defp load(key, binding, scope, root, ports, deadline, stop) do
    read_scope = Map.merge(scope, %{read_deadline: max(stop - 50, now()), read_retry: false})

    with true <- deadline - now() >= 220,
         {:ok, %{"complete" => true} = read} <-
           ProactiveAnchorRead.read(read_scope, root, :file, ports),
         {:ok, fresh} <- Drafts.scope_for(scope, ports, root.anchor_type),
         %{subject: subject} when subject == root.subject <- fresh.grants[root.anchor_type],
         ^binding <- binding(fresh, root) do
      value = recent(read["messages"], [root.subject | read["owner_ids"]])
      Server.call(__MODULE__, {:put, key, binding, value}, :infinity)
    else
      _ -> nil
    end
  end

  defp recent(messages, owners) do
    ordered =
      if Enum.all?(messages, & &1["ts"]),
        do: Enum.sort_by(messages, &Drafts.time_ms(&1["ts"])),
        else: messages

    latest = Enum.take(ordered, -4)

    turns =
      for m <- latest do
        speaker = if m["author_id"] in owners, do: "you", else: "peer"
        %{"speaker" => speaker, "text" => redact(m["text"])}
      end

    {turns, peer_time(List.last(turns), List.last(latest))}
  end

  defp peer_time(%{"speaker" => "peer", "text" => text}, %{"author_id" => id} = m)
       when text != "" and is_binary(id) and id != "" do
    if m["ts"] == nil, do: :undated, else: Drafts.time_ms(m["ts"])
  end

  defp peer_time(_, _), do: nil

  defp redact(text) do
    text
    |> SalixStore.CredentialRedaction.redact_untrusted_text()
    |> String.replace(~r{https?://\S+|(?<!\S)\S+@\S+|<@[\w-]+>}iu, "[redacted]")
    |> String.replace(
      ~r/\+?\d[\d\s-]{8,}\d|\b[0-9a-f]{32,}\b|\b[a-z0-9+\/_-]{40,}={0,2}/i,
      "[redacted]"
    )
    |> String.trim()
    |> String.slice(0, 240)
  end

  defp now, do: SystemsClock.monotonic_time(:millisecond)
end
