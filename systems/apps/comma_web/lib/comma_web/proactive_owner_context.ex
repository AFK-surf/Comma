defmodule CommaWeb.ProactiveOwnerContext do
  @moduledoc """
  Unified per-check owner context loaded once by `CommaWeb.ProactiveCheck`
  before batch screening.

  Consolidates known Home matters, portrait statements, on-demand notebook,
  active group worker anchors, member identity, and the read-only research
  snapshot (memory, pool, owner station tasks) with explicit load status so
  degraded personal reads are observable rather than silently empty.
  """

  require Logger

  alias CommaWeb.{
    MemberPortrait,
    ProactiveCheck,
    ProactiveNotebook,
    ProactiveOwner,
    ProactiveResearch
  }

  defstruct personal?: false,
            timezone: "Etc/UTC",
            identity: %{},
            known: [],
            statements: [],
            notebook: nil,
            worker_anchors: MapSet.new(),
            recent_consents: [],
            research_snapshot: %{},
            status: %{}

  @type source_status :: {:ok, non_neg_integer()} | :skipped | {:error, term()}
  @type t :: %__MODULE__{
          personal?: boolean(),
          timezone: String.t(),
          identity: map(),
          known: [map()],
          statements: [map()],
          notebook: String.t() | nil,
          worker_anchors: MapSet.t(),
          recent_consents: [map()],
          research_snapshot: map(),
          status: %{
            optional(:memory) => source_status(),
            optional(:pool) => source_status(),
            optional(:station_tasks) => source_status()
          }
        }

  @doc "Loads all read-only owner context for one screening pass."
  @spec load(map(), map(), String.t(), map(), map(), DateTime.t()) :: t()
  def load(workspace, ctx, home, profile, conversation, %DateTime{} = at) do
    personal? = ProactiveOwner.single_owner_workspace?(workspace, profile.user_id)
    known = ProactiveCheck.matters(conversation, profile.user_id, at)
    statements = MemberPortrait.statements(workspace)

    notebook =
      ProactiveNotebook.context(workspace, profile.user_id, ctx.agent_id, %{
        ctx: ctx,
        home: home,
        conversation: conversation,
        profile: profile,
        portrait: statements
      })

    worker_anchors = ProactiveCheck.active_worker_anchors(ctx.group_id)
    recent_consents = ProactiveCheck.recent_member_consents(workspace["id"], profile.user_id, at)
    research_snapshot = ProactiveResearch.snapshot(workspace, ctx, profile, at)

    identity =
      profile
      |> ProactiveCheck.member_identity()
      |> ProactiveCheck.attach_recent_connections(recent_consents)

    status = %{
      memory: Map.get(research_snapshot, :memory_docs_status, :skipped),
      pool: Map.get(research_snapshot, :pool_docs_status, {:ok, 0}),
      station_tasks: Map.get(research_snapshot, :station_docs_status, :skipped)
    }

    degraded =
      Enum.filter(status, fn {_k, v} -> match?({:error, _}, v) end)

    if degraded != [] do
      Logger.warning(
        "proactive_owner_context_degraded group_id=#{inspect(ctx[:group_id])} " <>
          "user_id=#{inspect(profile.user_id)} degraded=#{inspect(degraded)}"
      )
    end

    %__MODULE__{
      personal?: personal?,
      timezone: profile.timezone || "Etc/UTC",
      identity: identity,
      known: known,
      statements: statements,
      notebook: notebook,
      worker_anchors: worker_anchors,
      recent_consents: recent_consents,
      research_snapshot: research_snapshot,
      status: status
    }
  end

  @doc "Projects the loaded owner context into the pipeline context map."
  @spec to_pipeline_ctx(t(), [map()]) :: map()
  def to_pipeline_ctx(%__MODULE__{} = owner_ctx, history) when is_list(history) do
    %{
      history: history,
      timezone: owner_ctx.timezone,
      statements: owner_ctx.statements,
      known: owner_ctx.known,
      notebook: owner_ctx.notebook,
      identity: owner_ctx.identity,
      worker_anchors: owner_ctx.worker_anchors,
      recent_consents: owner_ctx.recent_consents
    }
  end
end
