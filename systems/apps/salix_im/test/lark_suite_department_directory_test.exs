defmodule SalixIM.LarkSuiteDepartmentDirectoryTest do
  @moduledoc """
  Department listing and member open_id expansion for Feishu and Lark
  (`SalixIM.Provider.Feishu.Directory` and `SalixIM.Provider.Lark.Directory`).
  """

  use SystemsClock.Case, async: false

  alias SalixIM.Provider.{Feishu, Lark}
  alias SalixIM.TestSupport.BanditServer

  defmodule FakeAPI do
    import Plug.Conn

    def init(agent), do: agent

    def call(conn, agent) do
      conn = fetch_query_params(conn)
      ["open-apis" | path] = conn.path_info
      state = Agent.get(agent, & &1)

      {status, body} =
        case path do
          ["auth", "v3", "tenant_access_token", "internal"] ->
            {200, %{"code" => 0, "tenant_access_token" => "t", "expire" => 7200}}

          ["contact", "v3", "scopes"] ->
            {200, %{"code" => 0, "data" => %{"department_ids" => ["0"], "user_ids" => []}}}

          ["contact", "v3", "departments", root, "children"] ->
            items = Map.get(state.children, root, [])
            {200, %{"code" => 0, "data" => %{"items" => items, "has_more" => false}}}

          ["contact", "v3", "departments", dept_id] ->
            case Map.get(state.names, dept_id) do
              nil -> {200, %{"code" => 0, "data" => %{"department" => %{"name" => ""}}}}
              name -> {200, %{"code" => 0, "data" => %{"department" => %{"name" => name}}}}
            end

          ["contact", "v3", "users", "find_by_department"] ->
            dept_id = conn.query_params["department_id"]

            if dept_id in state.fail_departments do
              {200, %{"code" => 99_991_400, "msg" => "rate limited"}}
            else
              items = Map.get(state.members, dept_id, [])
              {200, %{"code" => 0, "data" => %{"items" => items, "has_more" => false}}}
            end

          _other ->
            {404, %{"code" => 404, "msg" => "not found"}}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
    end
  end

  setup do
    agent =
      start_supervised!(
        {Agent,
         fn ->
           %{
             names: %{"od_eng" => "Engineering", "od_be" => "Backend", "od_des" => "Design"},
             children: %{
               "0" => [
                 %{
                   "open_department_id" => "od_eng",
                   "name" => "Engineering",
                   "parent_department_id" => "0"
                 },
                 %{
                   "open_department_id" => "od_be",
                   "name" => "Backend",
                   "parent_department_id" => "od_eng"
                 },
                 %{
                   "open_department_id" => "od_des",
                   "name" => "Design",
                   "parent_department_id" => "0"
                 }
               ],
               "od_eng" => [
                 %{
                   "open_department_id" => "od_be",
                   "name" => "Backend",
                   "parent_department_id" => "od_eng"
                 }
               ]
             },
             members: %{
               "od_eng" => [%{"open_id" => "ou_eng_1"}, %{"open_id" => "ou_shared"}],
               "od_be" => [%{"open_id" => "ou_be_1"}, %{"open_id" => "ou_shared"}],
               "od_des" => [%{"open_id" => "ou_des_1"}]
             },
             fail_departments: []
           }
         end}
      )

    prev = {
      SystemsRuntime.get_env(:salix_im, :feishu_api_base_url),
      SystemsRuntime.get_env(:salix_im, :lark_api_base_url)
    }

    api_base = BanditServer.serve_plug!(FakeAPI, agent) <> "/open-apis"
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, api_base)
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, api_base)
    Feishu.API.reset_token_cache()
    Lark.API.reset_token_cache()

    on_exit(fn ->
      for {key, val} <- Enum.zip([:feishu_api_base_url, :lark_api_base_url], Tuple.to_list(prev)) do
        if val,
          do: SystemsRuntime.put_env(:salix_im, key, val),
          else: SystemsRuntime.delete_env(:salix_im, key)
      end
    end)

    %{agent: agent}
  end

  for {provider, mod} <- [{"feishu", Feishu.Directory}, {"lark", Lark.Directory}] do
    test "#{provider}: lists departments with hierarchy paths and expands members fail-closed",
         %{agent: agent} do
      mod = unquote(mod)

      connect = %{
        "provider" => unquote(provider),
        "connect_id" => "con_#{unquote(provider)}",
        "app_id" => "cli_#{unquote(provider)}",
        "app_secret" => "secret"
      }

      assert {:ok, %{"complete" => true, "departments" => depts}} = mod.list_departments(connect)

      assert depts == [
               %{
                 "id" => "od_eng",
                 "name" => "Engineering",
                 "path" => "Engineering",
                 "parent_id" => "0"
               },
               %{
                 "id" => "od_be",
                 "name" => "Backend",
                 "path" => "Engineering / Backend",
                 "parent_id" => "od_eng"
               },
               %{
                 "id" => "od_des",
                 "name" => "Design",
                 "path" => "Design",
                 "parent_id" => "0"
               }
             ]

      # include_children: false reads only direct members of od_eng.
      assert {:ok, ["ou_eng_1", "ou_shared"]} =
               mod.department_member_open_ids(connect, [
                 %{"department_id" => "od_eng", "include_children" => false}
               ])

      # include_children: true expands od_be and deduplicates ou_shared.
      assert {:ok, ["ou_be_1", "ou_eng_1", "ou_shared"]} =
               mod.department_member_open_ids(connect, [
                 %{"department_id" => "od_eng", "include_children" => true}
               ])

      # A single failing department fails the whole expansion (never truncates).
      Agent.update(agent, &%{&1 | fail_departments: ["od_be"]})

      assert {:error, _reason} =
               mod.department_member_open_ids(connect, [
                 %{"department_id" => "od_eng", "include_children" => true}
               ])
    end
  end
end
