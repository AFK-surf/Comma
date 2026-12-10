defmodule CommaWeb.ProactiveFileDecideEndpoints do
  @moduledoc """
  `POST /v1/comma/proactive/file-decide`: the cloud ranking (T1) of the
  Proactive file recommendation (Lane F). A signed-in member of any role
  sends the redacted input text, its app category, the remaining client budget
  and 1-8 local candidate files described by metadata only. The server builds
  the two questions itself: `need` (`noul`, whether the input needs a local
  file) and `pick` (`choice` over the candidate ids and `none`).

  The body is a closed schema. Any other field (`questions`, `excerpt`,
  `peer_hint`, `content`, ...) is refused with 400 before any model call.
  Billing and the event archive use the Workspace and its Router session
  (`SalixAgent.Decide.proactive_file_decide_call/3`, `settlement: "record"`).

  A skipped ranking (budget left under 150 ms, `:llm` capacity yielded to
  foreground rounds, rate limited, timed out or unavailable) answers 200 with
  `ok: false` and `skipped_reason`: the client drops it silently.
  """

  import Ecto.Query
  import Plug.Conn

  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.Repo
  alias SalixAgent.{Control, Decide}
  alias SalixStore.RuntimeIds

  @fields ~w(workspace_id input_text app_category remaining_budget_ms candidates)
  @candidate_fields ~w(id name ext age_sec intent edge_match)
  @app_categories ~w(chat mail issue doc browser other)
  @intents ~w(screenshot clipboard download comma_attachment document saved)
  @ids for i <- 0..7, do: "c#{i}"
  @max_args 12 * 1024
  @skipped ~w(budget_exhausted yielded rate_limited timeout)

  def decide(conn, user, session) do
    started = SystemsClock.monotonic_time(:millisecond)
    body = conn.body_params || %{}

    with {:ok, workspace_id} <- workspace_id(body, session),
         {:ok, workspace} <- member_workspace(user, session, workspace_id),
         {:ok, request} <- request(body),
         {:ok, args} <- args(request) do
      deadline = started + request.remaining_budget_ms

      result =
        with {:ok, ctx} <- router_context(user, workspace) do
          Decide.proactive_file_decide_call(args, ctx, deadline: deadline)
        end

      json(conn, 200, reply(result, request.candidates, started))
    else
      {:error, :invalid} -> json(conn, 400, %{error: "invalid"})
      {:error, :forbidden} -> json(conn, 403, %{error: "forbidden"})
    end
  end

  # A restricted session is scoped to one Workspace and may omit it.
  defp workspace_id(%{"workspace_id" => id}, _session) when is_binary(id) and id != "",
    do: {:ok, id}

  defp workspace_id(body, %{"workspace_id" => id}) when is_binary(id) and id != "" do
    if Map.has_key?(body, "workspace_id"), do: {:error, :invalid}, else: {:ok, id}
  end

  defp workspace_id(_body, _session), do: {:error, :invalid}

  defp member_workspace(user, session, workspace_id) do
    with %Workspace{} = workspace <- Repo.get(Workspace, workspace_id),
         :ok <- Comma.Workspaces.session_scope(session, workspace_id, nil),
         true <- active_member?(workspace_id, user["id"]),
         :ok <- Comma.TeamWorkspaces.Availability.check(user, workspace) do
      {:ok, workspace}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp active_member?(workspace_id, user_id) when is_binary(user_id) do
    Repo.exists?(
      from(m in WorkspaceMembership,
        where: m.workspace_id == ^workspace_id and m.user_id == ^user_id and m.status == "active"
      )
    )
  end

  defp active_member?(_workspace_id, _user_id), do: false

  defp request(body) do
    with true <- Enum.all?(Map.keys(body), &(&1 in @fields)),
         %{
           "input_text" => text,
           "app_category" => category,
           "remaining_budget_ms" => budget,
           "candidates" => candidates
         } <- body,
         true <- text?(text, 2, 500),
         true <- category in @app_categories,
         true <- is_integer(budget) and budget in 1..500,
         true <- is_list(candidates) and length(candidates) in 1..8,
         true <- Enum.all?(candidates, &candidate?/1),
         # Ids are `c0..c{k-1}` in order: `pick` names a position the client can resolve.
         true <-
           Enum.map(candidates, & &1["id"]) == Enum.map(0..(length(candidates) - 1)//1, &"c#{&1}") do
      {:ok,
       %{
         input_text: text,
         app_category: category,
         remaining_budget_ms: budget,
         candidates: candidates
       }}
    else
      _ -> {:error, :invalid}
    end
  end

  defp candidate?(%{} = c) do
    Enum.sort(Map.keys(c)) == Enum.sort(@candidate_fields) and c["id"] in @ids and
      text?(c["name"], 1, 120) and text?(c["ext"], 0, 16) and is_integer(c["age_sec"]) and
      c["age_sec"] >= 0 and c["intent"] in @intents and is_boolean(c["edge_match"])
  end

  defp candidate?(_), do: false

  defp text?(value, min, max) do
    is_binary(value) and String.valid?(value) and String.length(value) in min..max//1
  end

  # Candidates appear only by their own metadata, once, in `pick`'s criteria.
  defp args(request) do
    criteria =
      Map.new(request.candidates, fn c -> {c["id"], describe(c)} end)
      |> Map.put("none", "None of the candidate files fits the input.")

    args = %{
      "state" => %{
        "task" =>
          "A member is typing in a #{request.app_category} app. " <>
            "Decide whether they mean to attach a local file now, and which recently used file.",
        "input" => request.input_text
      },
      "questions" => %{
        "need" => %{
          "type" => "noul",
          "instructions" =>
            "Does the input ask to attach, send or share a local file right now? " <>
              "Mentioning a file without wanting to send it, or declining to send one, is false."
        },
        "pick" => %{
          "type" => "choice",
          "instructions" =>
            "Choose the candidate file the input refers to, or none when no candidate fits.",
          "criteria" => criteria
        }
      }
    }

    if byte_size(Jason.encode!(args)) <= @max_args, do: {:ok, args}, else: {:error, :invalid}
  end

  defp describe(c) do
    ext = if c["ext"] == "", do: "no extension", else: "." <> c["ext"]
    context = if c["edge_match"], do: "linked to the current context", else: "no context link"

    "#{c["name"]} (#{ext}; #{String.replace(c["intent"], "_", " ")}; " <>
      "#{age(c["age_sec"])} old; #{context})"
  end

  defp age(s) when s < 60, do: "#{s} s"
  defp age(s) when s < 3_600, do: "#{div(s, 60)} min"
  defp age(s) when s < 86_400, do: "#{div(s, 3_600)} h"
  defp age(s), do: "#{div(s, 86_400)} d"

  # The Workspace owns the expected Group, and Control owns the Router session.
  defp router_context(user, workspace) do
    group_id = workspace.salix_group_id

    with agent_id when is_binary(agent_id) <- workspace.salix_router_agent_id,
         {:ok, %{"role" => "router", "group_id" => ^group_id} = agent} <-
           Control.get_record(agent_id),
         {:ok, session_id} <- RuntimeIds.persisted_router_session_id(agent) do
      {:ok,
       %{
         agent_id: agent_id,
         session_id: session_id,
         tenant_id: workspace.salix_tenant_id,
         group_id: group_id,
         billing_context: %{
           "billing_account_id" => workspace.billing_owner_id,
           "surface" => "comma",
           "product_owner_type" => "workspace",
           "product_owner_id" => workspace.id,
           "salix_tenant_id" => workspace.salix_tenant_id,
           "salix_group_id" => group_id,
           "salix_agent_id" => agent_id,
           "entrypoint" => "proactive_file",
           "actor_type" => "user",
           "actor_user_id" => user["id"]
         }
       }}
    else
      _ -> {:error, "unavailable"}
    end
  end

  defp reply({:ok, %{"model" => model, "answers" => answers}}, candidates, started) do
    %{"need" => %{"probability_bp" => need}, "pick" => pick} = answers
    probabilities = pick["probabilities_bp"]
    none = Map.get(probabilities, "none", 0)

    [top1, second] =
      candidates
      |> Enum.map(&Map.get(probabilities, &1["id"], 0))
      |> Enum.sort(:desc)
      |> Kernel.++([0, 0])
      |> Enum.take(2)

    %{
      ok: true,
      model: model,
      need_bp: need,
      pick: pick["choice"],
      top1_bp: top1,
      none_bp: none,
      margin_bp: if(pick["choice"] == "none", do: 0, else: top1 - max(none, second)),
      elapsed_ms: elapsed(started)
    }
  end

  defp reply({:error, code}, _candidates, started) do
    %{
      ok: false,
      skipped_reason: if(code in @skipped, do: code, else: "unavailable"),
      elapsed_ms: elapsed(started)
    }
  end

  defp elapsed(started), do: SystemsClock.monotonic_time(:millisecond) - started

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
