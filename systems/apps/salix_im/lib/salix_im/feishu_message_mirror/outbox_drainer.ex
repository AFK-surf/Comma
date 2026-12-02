defmodule SalixIM.FeishuMessageMirror.OutboxDrainer do
  @moduledoc """
  Moves Feishu mirror rows from `SalixStore.FeishuMirrorOutbox` into ClickHouse.

  One runs per Pod, on the same protocol as
  `SalixIM.SlackMessageMirror.OutboxDrainer`: claim the oldest batch, write it
  through `SalixIM.FeishuMessageMirror.write_batch/1`, delete on `:ok`, and
  otherwise defer the rows with a growing backoff. Nothing here discards a row.
  Two Pods take different rows (`SKIP LOCKED`), and a Pod that dies mid-batch
  leaves its rows to be claimed again when the lease expires.

  Bound: one batch of `batch_size` rows per tick per Pod, and an immediate
  next tick only while batches come back full.
  """

  use SystemsRuntime.Server

  alias SalixIM.Provider.LarkSuite.OutboxDrainer

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  def child_spec(opts) do
    %{id: opts[:name] || __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> SystemsRuntime.Server.start_link(__MODULE__, opts)
      name -> SystemsRuntime.Server.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Name of the supervisor that owns the drain tasks."
  @spec task_supervisor_name() :: atom()
  def task_supervisor_name(), do: OutboxDrainer.task_supervisor_name(@region)

  @impl true
  def init(opts), do: OutboxDrainer.init(opts, @region)

  @impl true
  def handle_info(message, state), do: OutboxDrainer.handle_info(message, state, @region)

  @doc """
  Claims and writes one batch. `:more` when the batch was full, `:idle` when
  nothing was claimable, `{:error, reason}` when the rows were deferred.
  """
  @spec drain_once(keyword()) :: :more | :idle | {:error, term()}
  def drain_once(opts \\ []), do: OutboxDrainer.drain_once(opts, @region)
end
