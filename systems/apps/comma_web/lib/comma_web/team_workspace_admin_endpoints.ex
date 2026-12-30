defmodule CommaWeb.TeamWorkspaceAdminEndpoints do
  @moduledoc """
  Read-only HTTP surface of the Team Workspace settings section. Every route
  needs a full signed-in session on the caller's own active `kind: "team"`
  Workspace (`CommaWeb.TeamWorkspaceAdminAuth.client_target/4`); CFT then
  authorizes `:read_org` on the live binding and membership and shapes each
  answer by the live role.

    * `GET /v1/comma/workspaces/:ws/team-admin/overview`: the CFT overview
      (`general`, `seats`, `permissions`, `security`, `usage`) plus this
      Workspace's own `plugins`, `skills`, and `mcp` summaries.
    * `GET /v1/comma/workspaces/:ws/team-admin/members?limit=&offset=&query=&role=&binding_status=`:
      one page of the org member directory (`binding_status` for owners and
      admins only).
    * `GET /v1/comma/workspaces/:ws/team-admin/icon`: the org icon bytes with
      an `ETag`; 404 when the org has none.

  Refusals map through `CommaWeb.TeamWorkspaceAdminAuth.http_error/1`
  (403 / 404 / 503, fail closed).
  """

  import Plug.Conn

  alias Comma.Ports.CftBridge
  alias CommaWeb.TeamWorkspaceAdminAuth

  @mcp_statuses ~w(connected needs_authorization failed)

  def overview(conn, workspace_id) do
    with_target(conn, workspace_id, fn user, session, target ->
      case CftBridge.get_team_admin_overview(target.principal, target.org_ref, target.request) do
        {:ok, %{} = overview} ->
          send_json(
            conn,
            200,
            Map.merge(overview, %{
              "workspace_id" => target.workspace["id"],
              "plugins" =>
                plugins(user, session, target.workspace, Comma.Locale.resolve(user, conn)),
              "skills" => skills(target.workspace),
              "mcp" => mcp(user, session, target.workspace)
            })
          )

        other ->
          respond_json(other, conn)
      end
    end)
  end

  def members(conn, workspace_id) do
    conn = fetch_query_params(conn)
    params = Map.take(conn.query_params, ~w(limit offset query role binding_status))

    with_target(conn, workspace_id, fn _user, _session, target ->
      target.principal
      |> CftBridge.list_team_admin_members(target.org_ref, params, target.request)
      |> with_avatars(target.workspace)
      |> respond_json(conn)
    end)
  end

  # CFT does not hold Comma avatars: each member whose Team Workspace is active
  # gets the `avatar` of its owner, read at `team-colleagues/:ws/avatar/:id`
  # (or as the viewer's own profile avatar on their own row).
  defp with_avatars({:ok, %{"members" => members} = page}, %{"org_id" => org_id})
       when is_list(members) and is_binary(org_id) do
    avatars =
      Comma.TeamWorkspaces.member_avatars(org_id, Enum.map(members, &member_id/1))

    {:ok,
     %{
       page
       | "members" =>
           Enum.map(members, fn
             %{} = member -> Map.put(member, "avatar", Map.get(avatars, member_id(member)))
             other -> other
           end)
     }}
  end

  defp with_avatars(result, _workspace), do: result

  defp member_id(%{"bft_user_id" => id}), do: id
  defp member_id(_member), do: nil

  def icon(conn, workspace_id) do
    with_target(conn, workspace_id, fn _user, _session, target ->
      case CftBridge.get_team_admin_icon(target.principal, target.org_ref, target.request) do
        {:ok, %{"content_type" => type, "data" => data, "etag" => etag}}
        when is_binary(type) and is_binary(data) ->
          conn =
            conn
            |> put_resp_header("cache-control", "private, no-cache")
            |> put_resp_header("etag", etag)

          if etag in if_none_match(conn) do
            send_resp(conn, 304, "")
          else
            conn
            |> put_resp_header("x-content-type-options", "nosniff")
            |> put_resp_content_type(type, nil)
            |> send_resp(200, data)
          end

        {:ok, _malformed} ->
          error(conn, :bft_subsystem_unavailable)

        {:error, reason} ->
          error(conn, reason)
      end
    end)
  end

  defp with_target(conn, workspace_id, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        with :ok <- full_session(session),
             {:ok, target} <- TeamWorkspaceAdminAuth.client_target(user, session, workspace_id) do
          fun.(user, session, target)
        else
          {:error, reason} -> error(conn, reason)
        end

      _ ->
        send_json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp full_session(%{"restricted" => true}), do: {:error, :forbidden}
  defp full_session(_session), do: :ok

  defp respond_json({:ok, body}, conn) when is_map(body), do: send_json(conn, 200, body)
  defp respond_json({:error, reason}, conn), do: error(conn, reason)
  defp respond_json(_other, conn), do: error(conn, :bft_subsystem_unavailable)

  defp error(conn, :invalid_page), do: send_json(conn, 400, %{error: "invalid_page"})

  defp error(conn, reason) do
    {status, code} = TeamWorkspaceAdminAuth.http_error(reason)
    send_json(conn, status, %{error: Atom.to_string(code)})
  end

  # ---- this Workspace's own catalog (Comma-side reads) ----

  defp plugins(user, session, workspace, locale) do
    case safely(fn -> Comma.Plugins.list(user, session, workspace["id"], locale: locale) end) do
      {:ok, plugins} when is_list(plugins) ->
        installed =
          plugins
          |> Enum.filter(&(&1["installed"] == true))
          |> Enum.map(&Map.take(&1, ~w(id name category)))

        %{
          "available" => true,
          "catalog_count" => length(plugins),
          "installed_count" => length(installed),
          "installed" => installed
        }

      _unavailable ->
        %{"available" => false}
    end
  end

  defp skills(workspace) do
    case safely(fn -> Comma.Skills.list_for_workspace(workspace) end) do
      {:ok, skills} when is_list(skills) -> %{"available" => true, "count" => length(skills)}
      _unavailable -> %{"available" => false}
    end
  end

  defp mcp(user, session, workspace) do
    case safely(fn -> CommaWeb.McpServers.list(user, session, workspace["id"]) end) do
      {:ok, %{"servers" => servers}} when is_list(servers) ->
        counts = Enum.frequencies_by(servers, & &1["status"])

        %{
          "available" => true,
          "count" => length(servers),
          "by_status" => Map.new(@mcp_statuses, &{&1, Map.get(counts, &1, 0)}),
          "servers" => Enum.map(servers, &Map.take(&1, ~w(id name status tools)))
        }

      _unavailable ->
        %{"available" => false}
    end
  end

  # One section failing does not fail the overview: it reports itself as
  # unavailable and the CFT sections still answer.
  defp safely(fun) do
    fun.()
  rescue
    _ -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end

  # ---- helpers ----

  defp if_none_match(conn) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
