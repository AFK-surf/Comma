defmodule SalixAnalytics.FeishuMirror.Sink do
  @moduledoc """
  ClickHouse writer for the Feishu message mirror.

  The same narrow Req + JSONEachRow shape as `SalixAnalytics.SlackMirror.Sink`,
  and for the same reason (see that moduledoc and
  `SalixAnalytics.Sink.ClickHouseTyped`).

  ## The layout probe is not a health check

  `feishu_messages` is a ReplacingMergeTree created with
  `CREATE TABLE IF NOT EXISTS`. A table precreated with the right columns and a
  different sorting key, partition key, or no `version` engine argument would
  accept every insert and then merge away messages it believes are duplicates,
  or let insertion order decide whether a recalled message comes back.
  `readiness/1` checks the engine family, partition key, sorting key, and the
  `version` argument in `engine_full`, and a confirmed mismatch stops writes.
  An unreachable server is a retryable outage and stays distinguishable.
  """

  alias SalixAnalytics.LarkSuite.Sink

  @region SalixAnalytics.LarkSuite.Mirror.feishu()

  @doc "Insert one batch of mirror rows."
  @spec write([map()], keyword()) :: :ok | {:error, term()}
  def write(rows, opts \\ []), do: Sink.write(rows, opts, @region)

  @doc """
  Confirms the destination is the table this writer was designed for.

  `{:error, {:feishu_mirror_table_layout_mismatch, table, what}}` only when the
  server answered and the answer was wrong; an unreachable server is
  `{:error, {:feishu_mirror_table_unavailable, table, reason}}`.
  """
  @spec readiness(keyword()) :: :ok | {:error, term()}
  def readiness(opts \\ []), do: Sink.readiness(opts, @region)

  @doc false
  def table(), do: Sink.table(@region)
end
