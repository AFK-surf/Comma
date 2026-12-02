defmodule SalixIM.FeishuMessageMirror.BackfillRunner do
  @moduledoc """
  Schedules Feishu mirror backfill passes.

  The same shape as `SalixIM.SlackMessageMirror.BackfillRunner`, and like it
  this process holds no correctness: which installation is being walked, when
  it is next due, and how far each container got are rows in
  `SalixStore.FeishuMirrorBackfillLedger`. Killing it, or running it on every
  Pod, changes throughput and nothing else.

    * **Discovery** pages every active Feishu connect and records it as an
      installation to walk.
    * **Work** leases the installation that has been due the longest and runs
      one `Backfill` pass. `:more` makes it due again at once, `:idle` defers it
      by `pass_interval_ms`, a failure by a fixed backoff.

  Bound per Pod: one discovery Task, one claim Task, and at most
  `max_concurrent_passes` pass Tasks. Empty claims arm one work timer for
  `work_idle_ms`. Discovery and pass completion share that timer. Stale timer
  deliveries cannot start claims. Work that wakes while a claim runs makes
  one more claim if that one comes back empty. Discovery keeps its separate page cadence.

  Each pass makes one Feishu request per `pace_ms` on its own app.
  """

  use SystemsRuntime.Server

  alias SalixIM.Provider.LarkSuite.BackfillRunner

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

  @doc "Name of the supervisor that owns the discovery and pass tasks."
  @spec task_supervisor_name() :: atom()
  def task_supervisor_name(), do: BackfillRunner.task_supervisor_name(@region)

  @impl true
  def init(opts), do: BackfillRunner.init(opts, @region)

  @impl true
  def handle_info(message, state), do: BackfillRunner.handle_info(message, state, @region)

  @doc "Leases one due installation and runs one pass over it."
  @spec run_once(keyword()) :: :empty | {:ok, Backfill.outcome()} | {:error, term()}
  def run_once(opts \\ []), do: BackfillRunner.run_once(opts, @region)

  @doc """
  Records one page of connected Feishu connects as installations to walk and
  returns the cursor for the next page.
  """
  @spec discover_once(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def discover_once(cursor, opts \\ []), do: BackfillRunner.discover_once(cursor, opts, @region)
end
