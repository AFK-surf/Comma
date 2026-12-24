defmodule SalixStore.ActingPerson do
  @moduledoc """
  Who a tool call acts for: the only way tool code learns a call's identity.

  An activation can hold several people. `SalixAgent.ToolCallProvenance` binds
  each call before any check and writes the binding under `:acting` (and the
  string-keyed provider context under `"acting"`); nothing else writes it, and
  tool contexts carry no `trusted_origin` (ast-grep rule
  `direct-acting-person`). The binding is one of:

    * `{:person, origin, source_message_id}`: a person's request, or a
      schedule, Loop or station acting for the person who delegated it;
    * `{:source, origin, source_message_id}`: the activation's one non-person
      source (a bot, an app, a Worker or Triage report, a signed Task
      command). It is no person's identity. Every tool that needs a person
      (credentials, a creator, a requester, a device, a calendar) reads
      `person/1` or `person!/1` and treats it as nobody; only placement and
      provenance (where a reply goes, which Task a grant names) read
      `origin/1`. Exception: in a sole-owner Workspace Router turn where
      `SalixAgent.Tools.PersonalIMSend.verified_sole_owner_principal/1` verifies
      that every origin belongs to that sole owner (including an owner-requested
      normal `agent_task` Worker report verified by `owner_agent_task?/4`,
      aligned with `parent_task_requester` inheritance), `SalixAgent.Tools.Schedules`
      and `SalixAgent.Loops` seal that sole owner as `ifc_creator`/`creator`, so
      the resulting schedule/Loop fires with that owner's delegated `{:person}`
      authority across all person-bound tools (not limited to personal IM);
    * `:unnamed`: several people wait and the call names none of them;
    * `:none`: nobody.
  """

  @type origin :: %{optional(String.t()) => term()}
  @type t ::
          {:person, origin(), String.t() | nil}
          | {:source, origin(), String.t() | nil}
          | :unnamed
          | :none

  @doc "The binding of a tool or provider context; `:none` when it carries none."
  @spec get(map() | nil) :: t()
  def get(ctx) when is_map(ctx), do: normalize(Map.get(ctx, :acting, Map.get(ctx, "acting")))
  def get(_ctx), do: :none

  @doc "The person the call acts for, or `nil`."
  @spec person(map() | nil) :: origin() | nil
  def person(ctx) do
    case get(ctx) do
      {:person, origin, _source} -> origin
      _ -> nil
    end
  end

  @doc """
  The origin the call carries: its person's, or the activation's one
  non-person source; `nil` for nobody or an unnamed call.
  """
  @spec origin(map() | nil) :: origin() | nil
  def origin(ctx) do
    case get(ctx) do
      {kind, origin, _source} when kind in [:person, :source] -> origin
      _ -> nil
    end
  end

  @doc "The request the call answers (its origin's source message), or `nil`."
  @spec source_message_id(map() | nil) :: String.t() | nil
  def source_message_id(ctx) do
    case get(ctx) do
      {kind, _origin, source} when kind in [:person, :source] -> source
      _ -> nil
    end
  end

  @doc "Whether several people wait and the call names none of them."
  @spec unnamed?(map() | nil) :: boolean()
  def unnamed?(ctx), do: get(ctx) == :unnamed

  @doc "The guidance a person-bound tool returns for a call bound to nobody."
  def guidance,
    do:
      "Several people wait in this activation. Name the person this call acts for: " <>
        "put their source_message_id on the call envelope (call {tool, params, source_message_id})."

  @doc """
  The person a person-bound tool acts for: their origin, or `nil` when the
  call has no person; raises the guidance when several people wait and the
  call names none.
  """
  @spec person!(map() | nil) :: origin() | nil
  def person!(ctx) do
    case get(ctx) do
      :unnamed -> raise guidance()
      {:person, origin, _source} -> origin
      _ -> nil
    end
  end

  @doc "As `origin/1`, raising the guidance for an unnamed call."
  @spec origin!(map() | nil) :: origin() | nil
  def origin!(ctx) do
    if unnamed?(ctx), do: raise(guidance()), else: origin(ctx)
  end

  @doc "Whether `source_message_id` names an unaddressed Group Triage batch."
  @spec group_triage_source_id?(term()) :: boolean()
  def group_triage_source_id?(id) when is_binary(id),
    do: String.contains?(String.trim(id), ":triage:")

  def group_triage_source_id?(_id), do: false

  @doc false
  # The string-keyed form for a provider context (it may cross JSON).
  def encode({kind, origin, source}) when kind in [:person, :source],
    do: %{"kind" => Atom.to_string(kind), "origin" => origin, "source_message_id" => source}

  def encode(:unnamed), do: %{"kind" => "unnamed"}
  def encode(_none), do: %{"kind" => "none"}

  defp normalize({kind, %{} = origin, source}) when kind in [:person, :source],
    do: {kind, origin, source}

  defp normalize(:unnamed), do: :unnamed

  defp normalize(%{"kind" => kind, "origin" => %{} = origin} = value)
       when kind in ["person", "source"],
       do: {String.to_existing_atom(kind), origin, value["source_message_id"]}

  defp normalize(%{"kind" => "unnamed"}), do: :unnamed
  defp normalize(_value), do: :none
end
