defmodule Comma.ChatSuggestionsTest do
  use ExUnit.Case, async: false

  alias Comma.ChatSuggestions
  alias SalixStore.Ids

  describe "conversation language" do
    @describetag :live_llm
    @describetag timeout: 120_000

    # Exercise generated text, not the spelling of a prompt or a scripted completion.
    for {name, locale, messages, chinese?} <- [
          {"Chinese conversation with English UI", "en",
           [
             %{"role" => "user", "content" => "这俩 PR 咋样了"},
             %{
               "role" => "assistant",
               "content" => "#1948 已合并。#1949 的 E2E Test 还在跑，其余检查已通过。要在检查通过后合并吗？"
             }
           ], true},
          {"English conversation with Chinese UI", "zh-CN",
           [
             %{"role" => "user", "content" => "What is the status of these two PRs?"},
             %{
               "role" => "assistant",
               "content" =>
                 "#1948 is merged. #1949 is waiting for E2E Test; all other checks passed. Should I merge it when green?"
             }
           ], false},
          {"user switches from English to Chinese", "en",
           [
             %{"role" => "user", "content" => "Check these two PRs."},
             %{"role" => "assistant", "content" => "Both are open."},
             %{"role" => "user", "content" => "现在进展怎么样了？"},
             %{"role" => "assistant", "content" => "#1948 已合并。#1949 还在等 E2E Test，其他检查已通过。"}
           ], true}
        ] do
      test name do
        config = SalixAgent.LiveLlmTestSupport.llm_config!()

        opts =
          config
          |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
          |> Map.put("max_tokens", 512)

        messages = unquote(Macro.escape(messages))

        request =
          messages
          |> ChatSuggestions.recent_exchange()
          |> ChatSuggestions.request_messages(unquote(locale))

        result = SalixLlm.Provider.complete(request, [], opts)
        assert elem(result, 0) == :final, inspect(result)
        suggestions = ChatSuggestions.parse(elem(result, 1))
        assert suggestions != []

        for suggestion <- suggestions, field <- ["label", "prompt"] do
          assert Regex.match?(~r/\p{Han}/u, suggestion[field]) == unquote(chinese?),
                 "wrong language in #{field}: #{suggestion[field]}"
        end

        assert Enum.any?(suggestions, &String.contains?(&1["prompt"], "#1949"))
      end
    end
  end

  describe "parse/1" do
    test "reads the documented shape and stamps ids" do
      assert [
               %{"id" => "sug_1", "label" => "Deploy this", "prompt" => "Deploy this."},
               %{"id" => "sug_2", "label" => "Add tests", "prompt" => "Add tests."}
             ] =
               ChatSuggestions.parse(~s({"suggestions":[
                 {"label":"Deploy this","prompt":"Deploy this."},
                 {"label":"Add tests","prompt":"Add tests."}
               ]}))
    end

    test "tolerates code fences and surrounding prose" do
      fenced = """
      Here you go:

      ```json
      {"suggestions":[{"label":"Ship it","prompt":"Open a PR."}]}
      ```
      """

      assert [%{"label" => "Ship it"}] = ChatSuggestions.parse(fenced)
    end

    test "ignores unknown keys rather than failing the payload" do
      assert [%{"id" => "sug_1", "label" => "Ship it", "prompt" => "Open a PR."}] =
               ChatSuggestions.parse(
                 ~s({"suggestions":[{"label":"Ship it","prompt":"Open a PR.","icon":"rocket"}]})
               )
    end

    test "drops unusable items and keeps the rest" do
      assert [%{"label" => "Keep me"}] =
               ChatSuggestions.parse(~s({"suggestions":[
                 {"label":"","prompt":"blank label"},
                 {"label":"no prompt"},
                 "not an object",
                 {"label":"Keep me","prompt":"Keep me too."}
               ]}))
    end

    test "keeps ranked alternatives, capped at four" do
      items = for n <- 1..6, do: %{"label" => "Choice #{n}", "prompt" => "Action #{n}"}
      parsed = ChatSuggestions.parse(Jason.encode!(%{"suggestions" => items}))
      assert Enum.map(parsed, & &1["prompt"]) == ["Action 1", "Action 2", "Action 3", "Action 4"]
    end

    test "drops overlong messages instead of truncating, preserving valid rank" do
      items = [
        %{"label" => "Too long", "prompt" => String.duplicate("a", 13)},
        %{"label" => "Wide Latin too long", "prompt" => String.duplicate("W", 13)},
        %{"label" => "Chinese too long", "prompt" => String.duplicate("界", 13)},
        %{"label" => "Emoji too long", "prompt" => String.duplicate("👩🏽‍💻", 13)},
        %{"label" => "Chinese boundary", "prompt" => String.duplicate("界", 12)},
        %{"label" => "ASCII boundary", "prompt" => String.duplicate("a", 12)},
        %{"label" => "Emoji boundary", "prompt" => String.duplicate("👩🏽‍💻", 12)},
        %{"label" => "Complete action", "prompt" => "Add\n tests."}
      ]

      parsed = ChatSuggestions.parse(Jason.encode!(%{"suggestions" => items}))

      assert Enum.map(parsed, & &1["prompt"]) ==
               [
                 String.duplicate("界", 12),
                 String.duplicate("a", 12),
                 String.duplicate("👩🏽‍💻", 12),
                 "Add tests."
               ]
    end

    test "clips labels without truncating the complete prompt" do
      parsed =
        ChatSuggestions.parse(
          Jason.encode!(%{
            "suggestions" => [
              %{"label" => String.duplicate("a", 80), "prompt" => "Add tests."}
            ]
          })
        )

      assert [%{"label" => label, "prompt" => "Add tests."}] = parsed
      assert String.length(label) == 60
    end

    test "answers with an empty row for anything unusable" do
      assert ChatSuggestions.parse("I'm sorry, I can't help with that.") == []
      assert ChatSuggestions.parse("{}") == []
      assert ChatSuggestions.parse(~s({"suggestions":"nope"})) == []
      assert ChatSuggestions.parse(~s({"suggestions":[]})) == []
      assert ChatSuggestions.parse(nil) == []
    end
  end

  describe "recent_exchange/1" do
    test "reads canonical Salix message resource blocks" do
      messages = [
        %{
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "show the report"}]
        },
        %{
          "actor_type" => "agent",
          "content" => [
            %{"type" => "text", "text" => "the report is ready"},
            %{"type" => "file", "file_name" => "report.pdf"}
          ]
        }
      ]

      assert ChatSuggestions.recent_exchange(messages) ==
               "user: show the report\nassistant: the report is ready"
    end

    test "starts at the third-most-recent user message" do
      messages =
        Enum.flat_map(1..5, fn index ->
          [
            %{"role" => "user", "content" => "ask #{index}"},
            %{"role" => "assistant", "content" => "answer #{index}"}
          ]
        end)

      transcript = ChatSuggestions.recent_exchange(messages)

      refute transcript =~ "ask 2"
      assert transcript =~ "user: ask 3"
      assert transcript =~ "assistant: answer 5"
    end

    test "keeps the whole transcript when it is shorter than the window" do
      messages = [
        %{"role" => "user", "content" => "only ask"},
        %{"role" => "assistant", "content" => "only answer"}
      ]

      assert ChatSuggestions.recent_exchange(messages) ==
               "user: only ask\nassistant: only answer"
    end

    test "drops rows with no text and non-lists" do
      messages = [
        %{"role" => "user", "content" => "kept"},
        %{"role" => "assistant", "content" => nil},
        %{"role" => "assistant"}
      ]

      assert ChatSuggestions.recent_exchange(messages) == "user: kept"
      assert ChatSuggestions.recent_exchange(nil) == ""
      assert ChatSuggestions.recent_exchange([]) == ""
    end

    test "returns empty when the conversation tail is a server-injected proactive notification" do
      messages = [
        %{"actor_type" => "user", "content" => [%{"type" => "text", "text" => "帮我看下 PR #1"}]},
        %{
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "PR #1 已通过，可以合并。"}]
        },
        %{
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "磁盘清理待确认"}],
          "metadata" => %{
            "proactive_automatic" => true,
            "mail_source" => ~s(["station_task","station:st-1:c-1"])
          }
        }
      ]

      assert ChatSuggestions.recent_exchange(messages) == ""
    end

    test "excludes proactive side-channel notifications when the latest turn is a live exchange" do
      messages = [
        %{
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "磁盘清理 OrbStack 170GB"}],
          "metadata" => %{
            "proactive_automatic" => true,
            "station_task_question" => %{"conversation_id" => "station:st-1:c-1"}
          }
        },
        %{
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "查一下今天部署状态"}]
        },
        %{
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "staging 已发到最新 main。"}]
        }
      ]

      transcript = ChatSuggestions.recent_exchange(messages)
      assert transcript == "user: 查一下今天部署状态\nassistant: staging 已发到最新 main。"
      refute transcript =~ "OrbStack"
    end

    test "reads platform_message roles and skips [[comma-context]] and standalone milestones" do
      messages = [
        %{
          "actor_type" => "system",
          "platform_message" => %{
            "provider" => "telegram",
            "role" => "user",
            "content" => [%{"type" => "text", "text" => "Check staging"}]
          },
          "content" => []
        },
        %{
          "actor_type" => "user",
          "content" => [%{"type" => "text", "text" => "[[comma-context]]\nhidden note"}]
        },
        %{
          "actor_type" => "agent",
          "content" => [%{"type" => "milestone", "text" => "Checked"}]
        },
        %{
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "Staging is healthy."}]
        }
      ]

      assert ChatSuggestions.recent_exchange(messages) ==
               "user: Check staging\nassistant: Staging is healthy."
    end
  end

  describe "generate_from_source/2" do
    test "asks the model in a dependency job and answers with its suggestions" do
      owner = self()
      tenant_id = Ids.new_tenant_id()
      agent_id = tenant_id |> Ids.new_group_id() |> Ids.new_agent_id()

      source = %{
        agent_id: agent_id,
        billing_context: %{},
        messages: [
          %{"role" => "user", "content" => "question"},
          %{"role" => "assistant", "content" => "answer"}
        ]
      }

      assert [%{"label" => "Ship it"}] =
               ChatSuggestions.generate_from_source(source,
                 locale: "en",
                 request_fun: fn transcript, _source, locale ->
                   send(owner, {:suggestion_request, self(), transcript, locale})
                   [%{"id" => "sug_1", "label" => "Ship it", "prompt" => "Open a PR."}]
                 end
               )

      assert_received {:suggestion_request, child, transcript, "en"}
      assert child != self()
      assert transcript =~ "assistant: answer"
    end

    test "answers with no suggestions before the Workspace has a Router agent" do
      owner = self()

      assert [] =
               ChatSuggestions.generate_from_source(
                 %{
                   agent_id: nil,
                   billing_context: %{},
                   status: :ready,
                   target_message_id: "msg_a1",
                   messages: [
                     %{"role" => "user", "content" => "q"},
                     %{"role" => "assistant", "content" => "a"}
                   ]
                 },
                 request_fun: fn _transcript, _source, _locale ->
                   send(owner, :model_called)
                   [%{"id" => "sug_1", "label" => "Sentinel", "prompt" => "Sentinel"}]
                 end
               )

      refute_received :model_called
    end

    test "honors Salix status and strict message_id matching without calling the model" do
      owner = self()
      tenant_id = Ids.new_tenant_id()
      agent_id = tenant_id |> Ids.new_group_id() |> Ids.new_agent_id()

      base = %{
        agent_id: agent_id,
        billing_context: %{},
        messages: [
          %{"role" => "user", "content" => "question"},
          %{"role" => "assistant", "content" => "answer"}
        ]
      }

      sentinel = fn _transcript, _source, _locale ->
        send(owner, :model_called)
        [%{"id" => "sug_1", "label" => "Sentinel", "prompt" => "Sentinel"}]
      end

      # Deferred -> no model call.
      assert [] =
               ChatSuggestions.generate_from_source(
                 Map.merge(base, %{status: :deferred, target_message_id: "msg_a1"}),
                 message_id: "msg_a1",
                 request_fun: sentinel
               )

      # Unchanged conditional revalidation -> no model call.
      assert [] =
               ChatSuggestions.generate_from_source(
                 Map.merge(base, %{status: :unchanged, target_message_id: "msg_a1"}),
                 message_id: "msg_a1",
                 known_target_message_id: "msg_a1",
                 request_fun: sentinel
               )

      # Ineligible target (nil) -> no model call.
      assert [] =
               ChatSuggestions.generate_from_source(
                 Map.merge(base, %{status: :ready, target_message_id: nil}),
                 request_fun: sentinel
               )

      # Stale message_id -> no model call.
      assert [] =
               ChatSuggestions.generate_from_source(
                 Map.merge(base, %{status: :ready, target_message_id: "msg_a2"}),
                 message_id: "msg_a1",
                 request_fun: sentinel
               )

      refute_received :model_called

      # Matching message_id -> calls model.
      assert [%{"label" => "Sentinel"}] =
               ChatSuggestions.generate_from_source(
                 Map.merge(base, %{status: :ready, target_message_id: "msg_a2"}),
                 message_id: "msg_a2",
                 request_fun: sentinel
               )

      assert_received :model_called
    end

    test "distinguishes genuine empty suggestions (:ok) from model errors (:error)" do
      tenant_id = Ids.new_tenant_id()
      agent_id = tenant_id |> Ids.new_group_id() |> Ids.new_agent_id()

      source = %{
        agent_id: agent_id,
        billing_context: %{},
        status: :ready,
        target_message_id: "msg_a1",
        messages: [
          %{"role" => "user", "content" => "question"},
          %{"role" => "assistant", "content" => "answer"}
        ]
      }

      assert {:ok, []} =
               ChatSuggestions.generate_from_source_result(source,
                 request_fun: fn _transcript, _source, _locale -> {:ok, []} end
               )

      assert {:error, :provider_timeout} =
               ChatSuggestions.generate_from_source_result(source,
                 request_fun: fn _transcript, _source, _locale -> {:error, :provider_timeout} end
               )

      assert {:error, _} =
               ChatSuggestions.generate_from_source_result(source,
                 request_fun: fn _transcript, _source, _locale -> raise "boom" end
               )
    end
  end

  describe "LLM cache stickiness and prompt_caching" do
    defmodule RecordingLLM do
      @moduledoc false
      def complete(_messages, _tools, opts) do
        Agent.update(:chat_suggestions_cache_recorder, &[opts | &1])

        {:final,
         Jason.encode!(%{
           "suggestions" => [%{"label" => "Check CI", "prompt" => "Check CI"}]
         })}
      end
    end

    defmodule MapMediaResolver do
      @moduledoc false
      def resolve(_agent_id) do
        {:ok,
         %{
           "analyze_config" => %{
             "provider" => "openai",
             "endpoint" => "https://api.openai.com/v1",
             "model" => "gpt-5.4",
             "prompt_caching" => true
           }
         }}
      end
    end

    defmodule NilMediaResolver do
      @moduledoc false
      def resolve(_agent_id), do: {:ok, nil}
    end

    defmodule KeywordLlmResolver do
      @moduledoc false
      def resolve(_agent_id) do
        {:ok, [provider: "openai", model: "gpt-5.4", prompt_caching: true]}
      end
    end

    setup do
      start_supervised!(%{
        id: :chat_suggestions_cache_recorder,
        start: {Agent, :start_link, [fn -> [] end, [name: :chat_suggestions_cache_recorder]]}
      })

      prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
      prev_media = SystemsRuntime.get_env(:salix_agent, :media_resolver)
      prev_resolver = SystemsRuntime.get_env(:salix_agent, :llm_resolver)

      SystemsRuntime.put_env(:salix_agent, :llm, RecordingLLM)

      on_exit(fn ->
        for {key, prev} <- [
              {:llm, prev_llm},
              {:media_resolver, prev_media},
              {:llm_resolver, prev_resolver}
            ] do
          if is_nil(prev),
            do: SystemsRuntime.delete_env(:salix_agent, key),
            else: SystemsRuntime.put_env(:salix_agent, key, prev)
        end
      end)

      :ok
    end

    test "sets stable prompt_cache_key and disables prompt_caching for map opts while preserving metering" do
      SystemsRuntime.put_env(:salix_agent, :media_resolver, MapMediaResolver)

      tenant_id = Ids.new_tenant_id()
      agent_id = tenant_id |> Ids.new_group_id() |> Ids.new_agent_id()
      billing = %{"surface" => "comma", "billing_account_id" => "acct_cs_1"}

      source = %{
        agent_id: agent_id,
        billing_context: billing,
        messages: [
          %{"role" => "user", "content" => "How is the PR?"},
          %{"role" => "assistant", "content" => "CI is running."}
        ]
      }

      assert [%{"label" => "Check CI", "prompt" => "Check CI"}] =
               ChatSuggestions.generate_from_source(source, locale: "en")

      assert [opts] = Agent.get(:chat_suggestions_cache_recorder, &Enum.reverse/1)
      assert is_map(opts)
      assert opts["prompt_caching"] == false
      refute Map.has_key?(opts, :prompt_caching)

      assert opts["prompt_cache_key"] ==
               SalixAgent.LLM.prompt_cache_key("comma:chat_suggestions:" <> agent_id)

      assert opts["entrypoint"] == "chat_suggestions"
      assert opts["actor_type"] == "system"
      assert opts["billing_context"] == billing
    end

    test "sets stable prompt_cache_key and disables prompt_caching for keyword opts while preserving metering" do
      SystemsRuntime.put_env(:salix_agent, :media_resolver, NilMediaResolver)
      SystemsRuntime.put_env(:salix_agent, :llm_resolver, KeywordLlmResolver)

      tenant_id = Ids.new_tenant_id()
      agent_id = tenant_id |> Ids.new_group_id() |> Ids.new_agent_id()
      billing = %{"surface" => "comma", "billing_account_id" => "acct_cs_2"}

      source = %{
        agent_id: agent_id,
        billing_context: billing,
        messages: [
          %{"role" => "user", "content" => "How is the PR?"},
          %{"role" => "assistant", "content" => "CI is running."}
        ]
      }

      assert [%{"label" => "Check CI", "prompt" => "Check CI"}] =
               ChatSuggestions.generate_from_source(source, locale: "en")

      assert [opts] = Agent.get(:chat_suggestions_cache_recorder, &Enum.reverse/1)
      assert Keyword.keyword?(opts)
      assert opts[:prompt_caching] == false

      assert opts[:prompt_cache_key] ==
               SalixAgent.LLM.prompt_cache_key("comma:chat_suggestions:" <> agent_id)

      assert opts[:entrypoint] == "chat_suggestions"
      assert opts[:actor_type] == "system"
      assert opts[:billing_context] == billing
    end
  end
end
