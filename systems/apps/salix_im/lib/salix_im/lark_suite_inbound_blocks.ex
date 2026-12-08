defmodule SalixIM.LarkSuiteInboundBlocks do
  @moduledoc """
  The recent Feishu and Lark events a Group's inbound gate refused or only
  observed (`SalixIM.LarkSuiteInboundGate`), for the CFT Data policy page.

  It keeps metadata only, never anything an event says: the time, the
  provider, the connect, the actor's open_id, whether the actor is from
  another tenant, whether it happened in a private chat or a group, the chat
  id and the reason. One Group has one record
  (`SalixStore.Keys.ctl_im_inbound_blocks/1`) of at most 100 entries; an
  entry older than seven days is dropped on the next write and never read.

  One actor refused for one reason on one connect is one entry: a repeat
  moves its time and adds to its count. A node writes the same entry at most
  once every ten minutes, and a Group's record at most 20 times a minute;
  what it skips is added to the entry's count on its next write. So a flood of
  events costs a few writes, and the record cannot grow past its bound.

  Only the gate's whitelist, external tenant and chat authorization answers
  are kept: a `"privacy"` Group's events and an unknown kind's are not.
  `record/3` never raises and never changes the gate's answer. The only reader
  is the CFT Data policy page of an Organization owner or admin
  (`SalixIM.MemoryWriters.recent_blocks/2`); no agent tool reads it.
  """

  require Logger

  alias SalixStore.{CasRecord, Keys}

  @table :salix_im_inbound_blocks
  @max_entries 100
  @retention_ms 7 * 24 * 60 * 60 * 1000
  @repeat_ms 10 * 60 * 1000
  @group_writes_per_minute 20
  # Node-local throttle rows; old rows are swept past this size.
  @max_rows 20_000
  @reasons ~w(external_sender not_in_inbound_whitelist chat_not_authorized)a

  @doc "Creates the node's throttle table; the application start process owns it."
  @spec create_table!() :: :ok
  def create_table! do
    if SystemsRuntime.ETS.whereis(@table) == :undefined do
      _ = SystemsRuntime.ETS.new(@table, [:named_table, :public, :set, write_concurrency: true])
    end

    :ok
  end

  @doc """
  Keeps one gate answer for `connect` when it refused or only observed an
  actor's event. `event` is `SalixIM.LarkSuiteInboundGate.event/2`, and
  `external?` whether its actor is from another tenant. Always `:ok`.
  """
  @spec record(map(), map(), boolean(), term()) :: :ok
  def record(connect, event, external?, {kind, reason})
      when kind in [:deny, :observe_only] and reason in @reasons and is_map(connect) do
    group_id = text(connect["group_id"])

    if group_id != "" do
      entry = entry(connect, event, external?, kind, reason)

      case admit(group_id, entry) do
        {:write, count} -> write(group_id, Map.put(entry, "count", count))
        :skip -> :ok
      end
    end

    :ok
  rescue
    exception ->
      Logger.warning("inbound block not kept", reason: Exception.message(exception))
      :ok
  catch
    kind, reason ->
      Logger.warning("inbound block not kept", reason: inspect({kind, reason}))
      :ok
  end

  def record(_connect, _event, _external?, _decision), do: :ok

  @doc "The Group's kept entries of the last seven days, newest first."
  @spec recent(String.t()) :: {:ok, [map()]} | {:error, term()}
  def recent(group_id) when is_binary(group_id) do
    case CasRecord.get(Keys.ctl_im_inbound_blocks(group_id)) do
      {:ok, record} -> {:ok, fresh(record["entries"], now())}
      {:error, :not_found} -> {:ok, []}
      {:error, _reason} = error -> error
    end
  end

  defp entry(connect, event, external?, kind, reason) do
    %{
      "at" => now(),
      "provider" => text(event[:provider]),
      "connect_id" => text(connect["connect_id"]),
      "open_id" => text(event[:actor_open_id]),
      "external" => external? == true,
      "chat_type" => chat_type(event),
      "chat_id" => text(event[:chat_id]),
      "reason" => Atom.to_string(reason),
      "decision" => Atom.to_string(kind)
    }
  end

  defp chat_type(%{chat_type: "p2p"}), do: "p2p"
  defp chat_type(%{chat_type: type}) when is_binary(type) and type != "", do: "group"
  defp chat_type(%{chat_id: chat_id}) when is_binary(chat_id) and chat_id != "", do: "group"
  defp chat_type(_event), do: ""

  # One write per entry every ten minutes and at most a few per Group a
  # minute, on this node. A skipped event adds to the entry's next count.
  defp admit(group_id, entry) do
    now = entry["at"]
    key = {:entry, group_id, identity(entry)}
    sweep()

    case SystemsRuntime.ETS.lookup(@table, key) do
      [{^key, last, _pending}] when now - last < @repeat_ms ->
        _ = SystemsRuntime.ETS.update_counter(@table, key, {3, 1})
        :skip

      previous ->
        pending =
          case previous do
            [{^key, _last, pending}] -> pending
            [] -> 0
          end

        burst = {:burst, group_id, div(now, 60_000)}
        writes = SystemsRuntime.ETS.update_counter(@table, burst, {2, 1}, {burst, 0})

        if writes > @group_writes_per_minute do
          SystemsRuntime.ETS.insert(@table, {key, now - @repeat_ms, pending + 1})
          :skip
        else
          SystemsRuntime.ETS.insert(@table, {key, now, 0})
          {:write, pending + 1}
        end
    end
  end

  defp sweep do
    if SystemsRuntime.ETS.info(@table, :size) > @max_rows,
      do: SystemsRuntime.ETS.delete_all_objects(@table)
  end

  defp write(group_id, entry) do
    id = identity(entry)

    case CasRecord.update(Keys.ctl_im_inbound_blocks(group_id), fn current ->
           entries = fresh(current && current["entries"], entry["at"])

           {same, others} = Enum.split_with(entries, &(identity(&1) == id))

           merged =
             case same do
               [previous | _] ->
                 entry
                 |> Map.put("count", int(previous["count"]) + entry["count"])
                 |> Map.put("first_at", int(previous["first_at"] || previous["at"]))

               [] ->
                 Map.put(entry, "first_at", entry["at"])
             end

           %{"group_id" => group_id, "entries" => Enum.take([merged | others], @max_entries)}
         end) do
      {:ok, _record} ->
        :ok

      {:error, reason} ->
        Logger.warning("inbound block not kept", reason: inspect(reason))
    end
  end

  defp fresh(entries, now) when is_list(entries) do
    entries
    |> Enum.filter(&(is_map(&1) and int(&1["at"]) > now - @retention_ms))
    |> Enum.sort_by(&int(&1["at"]), :desc)
  end

  defp fresh(_entries, _now), do: []

  defp identity(entry), do: {entry["connect_id"], entry["open_id"], entry["reason"]}

  defp now, do: SystemsClock.system_time(:millisecond)

  defp int(value) when is_integer(value), do: value
  defp int(_value), do: 0

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
