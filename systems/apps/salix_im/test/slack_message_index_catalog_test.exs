defmodule SalixIM.SlackMessageIndexCatalogTest do
  @moduledoc """
  Slack operation listings follow where the group message index runs: where it
  is inactive (production), `slack.message_search` and `slack.semantic_search`
  are absent from the API list and the manual. Dispatch metadata keeps them, so
  a direct call still reaches the operation's own unavailable error.
  """
  use SystemsClock.Case, async: false

  alias SalixIM.Provider.{Manuals, OperationRegistry}

  defmodule ActiveReader do
    @moduledoc false
    def active?, do: true
  end

  defmodule InactiveReader do
    @moduledoc false
    def active?, do: false
  end

  @index_ops ~w(slack.message_search slack.semantic_search)

  setup do
    previous = SystemsRuntime.get_env(:salix_im, :slack_message_search_reader)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, previous),
        else: SystemsRuntime.delete_env(:salix_im, :slack_message_search_reader)
    end)
  end

  test "a reader without active?/0 counts as inactive" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, __MODULE__)

    for listed <- listings(), op <- @index_ops, do: refute(op in listed, op)
  end

  test "an inactive message index hides its operations from every Slack listing" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, InactiveReader)

    for listed <- listings(), op <- @index_ops, do: refute(op in listed, op)

    for op <- @index_ops,
        do: assert({:ok, %{"safety" => "read"}} = OperationRegistry.metadata("slack", op))

    assert "slack.search" in OperationRegistry.api_names("slack")
  end

  test "an active message index lists its operations" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, ActiveReader)

    for listed <- listings(), op <- @index_ops, do: assert(op in listed, op)

    assert {:ok, %{"safety" => "read"}} =
             OperationRegistry.metadata("slack", "slack.message_search")
  end

  test "slack.search, slack.message_search, and slack.semantic_search schemas expose limit alias" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, ActiveReader)
    entries = Map.new(OperationRegistry.manual_api_entries("slack"), &{&1["name"], &1})

    search_schema = entries["slack.search"]["input_schema"]
    assert search_schema["additionalProperties"] == false
    assert Map.has_key?(search_schema["properties"], "count")
    assert Map.has_key?(search_schema["properties"], "limit")
    assert search_schema["properties"]["limit"]["maximum"] == 50

    for op <- @index_ops do
      schema = entries[op]["input_schema"]
      assert schema["additionalProperties"] == false
      assert Map.has_key?(schema["properties"], "count")
      assert Map.has_key?(schema["properties"], "limit")
      assert schema["properties"]["limit"]["maximum"] == 20

      [_query_branch, cursor_branch] = schema["oneOf"]
      disallowed_with_cursor = Enum.flat_map(cursor_branch["not"]["anyOf"], & &1["required"])
      assert "limit" in disallowed_with_cursor
      assert "count" in disallowed_with_cursor
    end
  end

  defmodule CaptureMessageSearchReader do
    @moduledoc false
    def active?, do: true

    def candidates(_scope, _connects, request) do
      if pid = SystemsRuntime.get_env(:salix_im, :test_message_search_pid) do
        send(pid, {:captured_request, request})
      end

      {:ok, []}
    end

    def current_sources(_tenant_id, _candidates), do: {:ok, %{}}
    def excerpts(_scope, _page), do: {:ok, []}
  end

  test "MessageSearch accepts limit alias, rejects conflicts/nil/unknown/invalid cursor, and passes count to reader" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, CaptureMessageSearchReader)
    test_pid = self()
    SystemsRuntime.put_env(:salix_im, :test_message_search_pid, test_pid)

    tenant_id = "t-msg-search-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    group_id = "g-msg-search-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    scope = %{tenant_id: tenant_id, group_id: group_id, agent_id: "agt-msg-search"}

    assert :ok =
             SalixStore.SlackSearchCatalog.remember_connects([
               %{
                 "tenant_id" => tenant_id,
                 "group_id" => group_id,
                 "connect_id" => "slack-c1",
                 "workspace_id" => "T1",
                 "active" => true
               }
             ])

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_im, :test_message_search_pid)

      SalixStore.Repo.query!(
        "DELETE FROM slack_semantic.search_connects WHERE tenant_id = $1",
        [tenant_id]
      )
    end)

    assert {:error, "pass either count or limit, not conflicting values"} =
             SalixIM.Provider.Slack.MessageSearch.search(scope, "", %{
               "query" => "deploy",
               "count" => 10,
               "limit" => 15
             })

    for bad <- [
          %{"query" => "deploy", "limit" => 25},
          %{"query" => "deploy", "limit" => nil},
          %{"query" => "deploy", "count" => nil},
          %{"query" => "deploy", "limit" => "7"}
        ] do
      assert {:error, err} = SalixIM.Provider.Slack.MessageSearch.search(scope, "", bad)
      assert err =~ "must be an integer between 1 and 20"
    end

    assert {:error, err_unknown} =
             SalixIM.Provider.Slack.MessageSearch.search(scope, "", %{
               "query" => "deploy",
               "foo" => "bar"
             })

    assert err_unknown =~ "unknown parameter(s): foo"
    assert err_unknown =~ "count (or limit)"

    for bad_cursor <- ["*", "not-a-uuid"] do
      assert {:error, err_cursor} =
               SalixIM.Provider.Slack.MessageSearch.search(scope, "", %{"cursor" => bad_cursor})

      assert err_cursor =~ "Invalid cursor"
      assert err_cursor =~ "next_cursor"
      refute err_cursor =~ "unavailable"
    end

    assert {:error, err_expired} =
             SalixIM.Provider.Slack.MessageSearch.search(scope, "", %{
               "cursor" => SystemsRuntime.Proc.uuid()
             })

    assert err_expired =~ "expired"

    # Non-default limit=7 and equal count=7/limit=7 execute through catalog and reach reader with count=7
    for {mode, params} <- [
          {"hybrid", %{"query" => "deploy", "limit" => 7}},
          {"semantic", %{"query" => "deploy", "limit" => 7}},
          {"hybrid", %{"query" => "deploy", "count" => 7, "limit" => 7}}
        ] do
      assert {:ok, %{"messages" => [], "next_cursor" => nil}} =
               SalixIM.Provider.Slack.MessageSearch.search(scope, "", params, mode)

      assert_received {:captured_request, req}
      assert req["count"] == 7
      assert req["mode"] == mode
      assert req["query"] == "deploy"
    end
  end

  defmodule RealSchemaIMProvider do
    @moduledoc false
    def list_connects(_agent_id), do: {:ok, [%{"connect_id" => "slack-1", "provider" => "slack"}]}
    def list_connects(agent_id, _ctx), do: list_connects(agent_id)
    def builtin_provider_manual("slack"), do: Manuals.manual("slack")
    def builtin_provider_manual(_other), do: {:error, :unsupported}
    def provider_manual("slack"), do: Manuals.manual("slack")
    def provider_manual("slack", _agent_id), do: Manuals.manual("slack")
    def provider_manual("slack", _agent_id, _ctx), do: Manuals.manual("slack")
    def provider_manual(_other), do: {:error, :unsupported}
    def provider_manual(other, _agent_id), do: provider_manual(other)
    def provider_manual(other, _agent_id, _ctx), do: provider_manual(other)
    def call_api(_agent_id, _provider, _api, _args), do: {:ok, %{"ok" => true}}
  end

  test "full tool dispatch schema validation admits limit alias and rejects unknown or out-of-range params" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, ActiveReader)
    prev_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, RealSchemaIMProvider)

    on_exit(fn ->
      if prev_provider,
        do: SystemsRuntime.put_env(:salix_agent, :im_provider_mod, prev_provider),
        else: SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
    end)

    tools =
      for name <- ~w(im_api.slack.search im_api.slack.message_search im_api.slack.semantic_search) do
        entry = SalixAgent.Tools.ImRouter.builtin_help_entry(name)
        assert is_map(entry), "expected builtin_help_entry for #{name}"
        entry
      end

    ctx =
      %{
        agent_id: "agt-schema-check",
        tenant_id: "t-schema-check",
        group_id: "g-schema-check",
        session_id: "s-schema-check",
        role: "router",
        runtime_kind: :internal,
        tool_disclosure: %{"tools" => tools}
      }
      |> SalixAgent.PolicyDecoder.with_ordinary_defaults()

    [
      search_ok,
      search_unknown,
      search_oob,
      search_null_limit,
      msg_ok,
      sem_ok,
      msg_unknown,
      msg_null_limit,
      msg_blank_query,
      msg_cursor_with_limit,
      msg_query_and_cursor,
      sem_blank_query,
      sem_cursor_with_limit,
      sem_query_and_cursor
    ] =
      SalixAgent.Tools.prepare_for_dispatch(
        [
          %{
            id: "c-search-ok",
            name: "im_api.slack.search",
            args: %{"connect_id" => "slack-1", "query" => "deploy", "limit" => 10}
          },
          %{
            id: "c-search-unknown",
            name: "im_api.slack.search",
            args: %{"connect_id" => "slack-1", "query" => "deploy", "foo" => "bar"}
          },
          %{
            id: "c-search-oob",
            name: "im_api.slack.search",
            args: %{"connect_id" => "slack-1", "query" => "deploy", "limit" => 51}
          },
          %{
            id: "c-search-null-limit",
            name: "im_api.slack.search",
            args: %{"connect_id" => "slack-1", "query" => "deploy", "limit" => nil}
          },
          %{
            id: "c-msg-ok",
            name: "im_api.slack.message_search",
            args: %{"query" => "deploy", "limit" => 10}
          },
          %{
            id: "c-sem-ok",
            name: "im_api.slack.semantic_search",
            args: %{"query" => "deploy", "limit" => 10}
          },
          %{
            id: "c-msg-unknown",
            name: "im_api.slack.message_search",
            args: %{"query" => "deploy", "foo" => "bar"}
          },
          %{
            id: "c-msg-null-limit",
            name: "im_api.slack.message_search",
            args: %{"query" => "deploy", "limit" => nil}
          },
          %{
            id: "c-msg-blank-query",
            name: "im_api.slack.message_search",
            args: %{"query" => " "}
          },
          %{
            id: "c-msg-cursor-limit",
            name: "im_api.slack.message_search",
            args: %{"cursor" => "abc", "limit" => 5}
          },
          %{
            id: "c-msg-query-cursor",
            name: "im_api.slack.message_search",
            args: %{"query" => "deploy", "cursor" => "abc"}
          },
          %{
            id: "c-sem-blank-query",
            name: "im_api.slack.semantic_search",
            args: %{"query" => " "}
          },
          %{
            id: "c-sem-cursor-limit",
            name: "im_api.slack.semantic_search",
            args: %{"cursor" => "abc", "limit" => 5}
          },
          %{
            id: "c-sem-query-cursor",
            name: "im_api.slack.semantic_search",
            args: %{"query" => "deploy", "cursor" => "abc"}
          }
        ],
        ctx
      )

    refute search_ok[:guidance_reason]
    assert search_unknown[:guidance_reason] == "invalid_params"
    assert search_unknown[:guidance_error] =~ "unknown params: foo"
    assert search_oob[:guidance_reason] == "invalid_params"
    assert search_oob[:guidance_error] =~ "limit must be <= 50"
    refute search_null_limit[:guidance_reason]
    refute msg_ok[:guidance_reason]
    refute sem_ok[:guidance_reason]
    assert msg_unknown[:guidance_reason] == "invalid_params"
    assert msg_unknown[:guidance_error] =~ "unknown params: foo"
    refute msg_null_limit[:guidance_reason]

    assert {:error, "limit must be an integer between 1 and 50"} =
             SalixIM.Provider.Slack.MessageRead.search(
               %{},
               %{"id" => "slack-1", "workspace_id" => "T1"},
               %{"query" => "deploy", "limit" => nil}
             )

    for invalid_one_of <- [
          msg_blank_query,
          msg_cursor_with_limit,
          msg_query_and_cursor,
          sem_blank_query,
          sem_cursor_with_limit,
          sem_query_and_cursor
        ] do
      assert invalid_one_of[:guidance_reason] == "invalid_params"
      assert invalid_one_of[:guidance_error] =~ "start a new search with non-empty query"
      assert invalid_one_of[:guidance_error] =~ "continue pagination with cursor alone"
    end
  end

  defp listings do
    [
      OperationRegistry.api_names("slack"),
      Enum.map(OperationRegistry.manual_api_entries("slack"), & &1["name"]),
      Manuals.api_names("slack")
    ]
  end
end
