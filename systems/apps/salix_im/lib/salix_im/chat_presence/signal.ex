defmodule SalixIM.ChatPresence.Signal do
  @moduledoc """
  The intersection of ProjectSignal group bindings and full account memberships.
  """

  @behaviour SalixIM.ChatPresence.Adapter

  alias SalixIM.ChatPresence
  alias SalixIM.Ports.SignalAccount

  require Logger

  @impl true
  def fetch_page(connect, nil) do
    connect
    |> group_bindings()
    |> Enum.group_by(& &1["account_id"])
    |> Enum.reduce_while({:ok, []}, fn {account, bindings}, {:ok, rows} ->
      case SignalAccount.group_memberships(account, Enum.map(bindings, & &1["peer"])) do
        {:ok, groups} ->
          bound = Map.new(bindings, &{&1["peer"], &1["display_name"]})

          matches =
            for %{"peer" => peer} = group <- groups, Map.has_key?(bound, peer) do
              %{
                "chat_id" => peer,
                "dedupe_key" => "signal:" <> peer,
                "dedupe_scope" => "global",
                "name" => group["title"] || bound[peer],
                "observed_boundary" => "unknown",
                "boundary_basis" => "platform_no_boundary"
              }
            end

          {:cont, {:ok, matches ++ rows}}

        {:error, _} ->
          {:halt, {:error, :read_failed}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, rows, nil}
      {:error, _} = error -> error
    end
  end

  def fetch_page(_connect, _cursor), do: {:error, :invalid_pagination}

  @doc false
  def binding_added(connect, %{"kind" => "group"}),
    do: project(fn -> ChatPresence.invalidate_connect(connect) end)

  def binding_added(_connect, _binding), do: :ok

  @doc "A peer with no remaining group binding takes effect before the next pass."
  def binding_removed(connect, %{"kind" => "group", "peer" => peer}, event_ts) do
    project(fn ->
      with :ok <- ChatPresence.invalidate_connect(connect) do
        if Enum.any?(group_bindings(connect), &(&1["peer"] == peer)) do
          :ok
        else
          with {:ok, scope} <- ChatPresence.cft_scope(connect) do
            scope = Map.put(scope, "config_version", connect["coverage_config_version"])
            ChatPresence.mark_left(scope, peer, event_ts)
          end
        end
      end
    end)
  end

  def binding_removed(_connect, _binding, _event_ts), do: :ok

  defp project(write) do
    case write.() do
      {:error, reason} when reason != :out_of_scope -> projection_failed()
      _ -> :ok
    end
  rescue
    _ -> projection_failed()
  catch
    _, _ -> projection_failed()
  end

  defp projection_failed do
    Logger.warning("Signal chat presence projection write failed")
    :ok
  end

  defp group_bindings(connect) do
    for %{"kind" => "group", "peer" => "group:" <> _, "account_id" => id} = binding <-
          List.wrap(connect["signal_bindings"]),
        is_binary(id) and id != "",
        do: binding
  end
end
